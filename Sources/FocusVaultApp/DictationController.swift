import AppKit
import AVFoundation
import Combine
import Darwin
import Foundation

/// One app-wide capture worker, with lifecycle and UI changes serialized on the main run loop.
final class DictationController: ObservableObject {
    enum State: String { case off, starting, ready, recording, transcribing, recovering, failed, stopping }
    @Published private(set) var state: State = .off
    @Published private(set) var message = "Hold Fn to dictate"
    private(set) var process: Process?
    let library: DictationLibrary
    @Published private(set) var level: Double = 0
    @Published private(set) var standalone: StandaloneWhisperFlow.Status = .absent
    var standaloneRunning: Bool { standalone != .absent }
    @Published private(set) var recordingToPad = false
    @Published var draft = ""
    @Published var model: DictationModel { didSet { defaults.set(model.rawValue, forKey: "Vaulty.speech.model") } }
    @Published var useFn: Bool { didSet { defaults.set(useFn, forKey: "Vaulty.speech.fn") } }
    @Published var saveHistory: Bool { didSet { defaults.set(saveHistory, forKey: "Vaulty.speech.history") } }
    private var panel: DictationPanel?
    private var input: Pipe?
    private var requiresAction = false
    var canConfigure: Bool { process == nil && retry == nil && (state == .off || state == .failed) }
    private let defaults: UserDefaults
    private let standaloneProbe: (() -> StandaloneWhisperFlow.Status)?
    private lazy var inputMonitor = StandaloneWhisperFlow { [weak self] in self?.refreshStandalone() }
    private var standaloneLevels: DispatchSourceRead?
    private var meterExpiry: Timer?
    private let makeProcess: () throws -> Process
    private var timer: Timer?
    private var output: Pipe?
    private var errors: Pipe?
    private var buffer = Data()
    private var enabled = false
    private var restored = false
    private var generation = 0
    private var attempts = 0
    private var retry: DispatchWorkItem?
    private var lastHeartbeat = Date()
    private var stateSince = Date()
    private var lastCheck = Date()
    private var healthySince: Date?
    private var recoveringExit = false
    private var lastFailure: String?
    static let preferenceKey = "Vaulty.speech.enabled"

    init(defaults: UserDefaults = .standard, library: DictationLibrary = DictationLibrary(),
         standaloneProbe: (() -> StandaloneWhisperFlow.Status)? = nil,
         makeProcess: @escaping () throws -> Process = DictationController.bundledProcess) {
        self.defaults = defaults
        self.standaloneProbe = standaloneProbe
        self.makeProcess = makeProcess
        self.library = library
        model = DictationModel(rawValue: defaults.string(forKey: "Vaulty.speech.model") ?? "") ?? .cohere
        // New setups use Fn. Preserve an existing bar-only setup that used the old implicit default.
        let wasUsingBar = defaults.bool(forKey: Self.preferenceKey) && FileManager.default.fileExists(
            atPath: StandaloneWhisperFlow.directory.appendingPathComponent("start.sh").path)
        useFn = defaults.object(forKey: "Vaulty.speech.fn") as? Bool ?? !wasUsingBar
        saveHistory = defaults.object(forKey: "Vaulty.speech.history") as? Bool ?? true
    }

    deinit {
        standaloneLevels?.cancel()
        meterExpiry?.invalidate()
        timer?.invalidate()
        retry?.cancel()
        output?.fileHandleForReading.readabilityHandler = nil
        errors?.fileHandleForReading.readabilityHandler = nil
        if let process, process.isRunning { process.terminate() }
    }

    static func bundledProcess() throws -> Process {
        guard let resources = Bundle.main.resourceURL else { throw DictationError.missingRuntime }
        let script = resources.appendingPathComponent("DictationAgent/service.py")
        let python = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/whisperflow-cohere/bin/python")
        guard FileManager.default.fileExists(atPath: script.path),
              FileManager.default.isExecutableFile(atPath: python.path) else {
            throw DictationError.missingRuntime
        }
        let child = Process()
        child.executableURL = python
        child.arguments = ["-u", script.path]
        child.currentDirectoryURL = script.deletingLastPathComponent()
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        // Local inference uses the installed cache. The API key belongs only to the selected engine.
        environment.removeValue(forKey: "OPENAI_API_KEY")
        environment.removeValue(forKey: "VAULTY_DICTATION_KEY")
        environment["HF_HUB_OFFLINE"] = "1"
        child.environment = environment
        return child
    }

    func attachPanel() {
        guard panel == nil else { return }
        refreshStandalone()
        panel = DictationPanel(controller: self)
        panel?.show(for: self)
    }

    func refreshStandalone() {
        let status = standaloneProbe?() ?? inputMonitor.status()
        if standaloneProbe == nil, standaloneLevels == nil,
           FileManager.default.fileExists(atPath: StandaloneWhisperFlow.directory.appendingPathComponent("voice_meter.py").path) {
            standaloneLevels = StandaloneWhisperFlow.observeLevels(in: StandaloneWhisperFlow.directory) { [weak self] sample in
                self?.receiveStandaloneLevel(sample)
            }
        }
        // A live stream is authoritative even if Core Audio coalesces its notifications.
        if meterExpiry != nil && status != .absent { return }
        if status == .absent {
            meterExpiry?.invalidate()
            meterExpiry = nil
        }
        setStandalone(status)
    }

    func receiveStandaloneLevel(_ sample: Double?) {
        // Vaulty may have launched before the listener. Confirm its identity on first input.
        if !standaloneRunning && sample != nil { refreshStandalone() }
        guard standaloneRunning else { return }
        guard let sample else {
            meterExpiry?.invalidate()
            meterExpiry = nil
            setStandalone(.running)
            return
        }
        if meterExpiry == nil {
            let expiry = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.meterExpiry = nil
                if self.state != .recording { self.level = 0 }
                self.refreshStandalone()
            }
            RunLoop.main.add(expiry, forMode: .common)
            meterExpiry = expiry
        }
        meterExpiry?.fireDate = Date().addingTimeInterval(0.5)
        setStandalone(.listening)
        if state != .recording { level = sample }
    }

    private func setStandalone(_ status: StandaloneWhisperFlow.Status) {
        guard standalone != status else { return }
        if state != .recording && level != 0 { level = 0 }
        standalone = status
        panel?.show(for: self)
    }

    var barMode: DictationBarFace.Mode {
        if state == .recording { return .recording }
        if standalone == .listening { return .standalone }
        if useFn { return .hidden }
        if state == .transcribing { return .transcribing }
        return state == .ready ? .ready : .hidden
    }

    var acceptsBarInput: Bool {
        !useFn && !recordingToPad && (barMode == .ready || barMode == .recording)
    }

    func requestStart() {
        guard canConfigure else { return }
        guard AXIsProcessTrusted() else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
            transition(.failed, "Allow Vaulty in Privacy & Security → Accessibility, then try again.")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: start()
        case .notDetermined:
            transition(.starting, "Waiting for microphone access…")
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.state == .starting, self.process == nil else { return }
                    if granted { self.start() } else { self.microphoneDenied() }
                }
            }
        default: microphoneDenied()
        }
    }

    private func microphoneDenied() {
        transition(.failed, "Allow Vaulty in Privacy & Security → Microphone, then try again.")
    }

    enum Command: String {
        case start, finish
        case padStart = "pad-start", padFinish = "pad-finish", padCancel = "pad-cancel"
    }

    func send(_ command: Command) {
        guard let input, process?.isRunning == true else { return }
        do { try input.fileHandleForWriting.write(contentsOf: Data((command.rawValue + "\n").utf8)) }
        catch { recover("Lost contact with the dictation worker") }
    }

    func restoreEnabledState() {
        guard !restored else { return }
        restored = true
        if defaults.bool(forKey: Self.preferenceKey) { start() }
    }

    func start() {
        guard process == nil, retry == nil else { return }
        restored = true
        enabled = true
        attempts = 0
        lastFailure = nil
        defaults.set(useFn, forKey: "Vaulty.speech.fn")
        defaults.set(true, forKey: Self.preferenceKey)
        ensureTimer()
        launch()
    }

    func stop() {
        restored = true
        enabled = false
        defaults.set(false, forKey: Self.preferenceKey)
        retry?.cancel()
        retry = nil
        recoveringExit = false
        guard let child = process else {
            transition(.off, "Hold Fn to dictate")
            timer?.invalidate()
            timer = nil
            return
        }
        transition(.stopping, "Stopping dictation…")
        terminate(child)
    }

    private func ensureTimer() {
        guard timer == nil else { return }
        lastCheck = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkHealth() }
        timer.tolerance = 1
        self.timer = timer
    }

    private func launch() {
        guard enabled, process == nil else { return }
        generation += 1
        let token = generation
        buffer.removeAll(keepingCapacity: false)
        healthySince = nil
        recoveringExit = false
        requiresAction = false
        transition(.starting, model.isLocal ? "Loading Cohere Transcribe 2…" : "Preparing OpenAI dictation…")
        lastHeartbeat = Date()
        do {
            // Check restored settings and crash retries as well as the Settings toggle.
            if useFn {
                refreshStandalone()
                if standaloneRunning { throw DictationError.fnInUse }
            }
            let child = try makeProcess()
            let stdout = Pipe()
            let stderr = Pipe()
            output = stdout
            errors = stderr
            var environment = child.environment ?? ProcessInfo.processInfo.environment
            environment["VAULTY_DICTATION_MODEL"] = model.rawValue
            environment["VAULTY_DICTATION_SHORTCUT"] = useFn ? "fn" : "bar"
            environment["VAULTY_DICTATION_DICTIONARY"] = library.directory.appendingPathComponent("dictionary.json").path
            environment["VAULTY_DICTATION_KEY"] = model.isLocal ? nil : try DictationKeychain.read()
            child.environment = environment
            let commands = Pipe()
            _ = fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            child.standardInput = commands
            input = commands
            child.standardOutput = stdout
            child.standardError = stderr
            // Drain diagnostics without retaining transcripts, tracebacks or an unbounded log.
            stderr.fileHandleForReading.readabilityHandler = { handle in
                if handle.availableData.isEmpty { handle.readabilityHandler = nil }
            }
            stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil; return }
                DispatchQueue.main.async { self?.receive(data, generation: token) }
            }
            child.terminationHandler = { [weak self] child in
                DispatchQueue.main.async { self?.didExit(child, generation: token) }
            }
            process = child
            try child.run()
        } catch {
            clearPipes()
            process = nil
            enabled = false
            defaults.set(false, forKey: Self.preferenceKey)
            transition(.failed, error.localizedDescription)
            // Missing configuration is not repairable by a restart loop.
            timer?.invalidate()
            timer = nil
        }
    }

    private func receive(_ data: Data, generation token: Int) {
        guard token == generation, process != nil, state != .stopping, !recoveringExit else { return }
        guard buffer.count + data.count <= 262_144 else {
            recover("Dictation sent an invalid status stream")
            return
        }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let event = try? JSONDecoder().decode(DictationEvent.self, from: line) else {
                recover("Dictation sent an unreadable event")
                return
            }
            if let value = event.level {
                if state == .recording { level = min(max(value, 0), 1) }
                continue
            }
            if let text = event.transcript, let seconds = event.seconds {
                if event.pad == true && model.isLocal && !text.isEmpty {
                    if let last = draft.last, !last.isWhitespace { draft += " " }
                    draft += text
                }
                if saveHistory && !text.isEmpty { library.append(text, model: model, seconds: seconds) }
                continue
            }
            guard let detail = event.message, let next = State(rawValue: event.state ?? ""),
                  [.starting, .ready, .recording, .transcribing, .recovering, .failed].contains(next) else {
                recover("Dictation sent an invalid status")
                return
            }
            lastHeartbeat = Date()
            if next == .failed {
                requiresAction = event.requiresAction == true
                recover(String(detail.prefix(180)))
                return
            } else {
                if healthySince == nil && next == .ready { healthySince = Date() }
                transition(next, String(detail.prefix(180)), pad: event.pad == true)
            }
        }
    }

    func checkHealth(at now: Date = Date()) {
        let resumed = now.timeIntervalSince(lastCheck) > 15
        lastCheck = now
        if resumed {
            // Give the child one heartbeat after wake before declaring it unresponsive.
            lastHeartbeat = now
            stateSince = now
        }
        guard enabled, let child = process, child.isRunning, state != .stopping else { return }
        if let healthySince, now.timeIntervalSince(healthySince) > 60 { attempts = 0 }
        let elapsed = now.timeIntervalSince(stateSince)
        let stalled = (state == .starting && elapsed > 120)
            || (state == .transcribing && elapsed > 120)
            || (state == .recording && elapsed > 180)
            || (state == .recovering && elapsed > 30)
        if now.timeIntervalSince(lastHeartbeat) > 20 || stalled {
            recover("Dictation stopped responding")
        }
    }

    private func recover(_ reason: String) {
        guard state != .stopping, !recoveringExit else { return }
        lastFailure = reason
        recoveringExit = true
        transition(.recovering, reason)
        if let child = process { terminate(child) }
    }

    private func terminate(_ child: Process) {
        guard child.isRunning else { return }
        child.terminate()
        // Escalate only this retained, still-running child; never search/kill by process name.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak child] in
            guard let self, let child, self.process === child, child.isRunning else { return }
            kill(child.processIdentifier, SIGKILL)
        }
    }

    private func didExit(_ child: Process, generation token: Int) {
        guard generation == token, process === child else { return }
        process = nil
        clearPipes()
        healthySince = nil
        guard enabled else {
            transition(.off, "Hold Fn to dictate")
            timer?.invalidate()
            timer = nil
            return
        }
        guard !requiresAction, attempts < 3 else {
            enabled = false
            defaults.set(false, forKey: Self.preferenceKey)
            transition(.failed, lastFailure ?? "Dictation keeps exiting. Check microphone and Accessibility permissions, then Retry.")
            timer?.invalidate()
            timer = nil
            return
        }
        attempts += 1
        let delay = Double(1 << attempts)
        transition(.recovering, "Worker exited. Restarting in \(Int(delay))s…")
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.enabled, self.generation == token else { return }
            self.retry = nil
            self.launch()
        }
        retry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func transition(_ next: State, _ detail: String, pad: Bool = false) {
        let recording = next == .recording && pad
        if recordingToPad != recording { recordingToPad = recording }
        guard state != next || message != detail else { return }
        if state != next { stateSince = Date(); state = next }
        if message != detail { message = detail }
        if next != .recording && level != 0 { level = 0 }
        panel?.show(for: self)
    }

    private func clearPipes() {
        output?.fileHandleForReading.readabilityHandler = nil
        errors?.fileHandleForReading.readabilityHandler = nil
        input = nil
        output = nil
        errors = nil
        buffer.removeAll(keepingCapacity: false)
    }
}

private struct DictationEvent: Decodable {
    let state: String?
    let message: String?
    let requiresAction: Bool?
    let level: Double?
    let transcript: String?
    let seconds: Double?
    let pad: Bool?
}

private enum DictationError: LocalizedError {
    case missingRuntime
    case fnInUse
    var errorDescription: String? {
        switch self {
        case .missingRuntime: return "Open the packaged Vaulty app and install the WhisperFlow Python environment to enable dictation."
        case .fnInUse: return "Standalone WhisperFlow is using Fn. Turn off Hold Fn in Settings or stop the standalone listener."
        }
    }
}
