import Combine
import Darwin
import Foundation

/// Owns one optional Python worker; no transcript/history storage and no polling subprocesses.
final class DictationController: ObservableObject {
    enum State: String { case off, starting, ready, recording, transcribing, recovering, failed, stopping }
    @Published private(set) var state: State = .off
    @Published private(set) var message = "Hold Fn to dictate"
    private(set) var process: Process?
    private let defaults: UserDefaults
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
    static let preferenceKey = "Vaulty.dictation.enabled"

    init(defaults: UserDefaults = .standard, makeProcess: @escaping () throws -> Process = DictationController.bundledProcess) {
        self.defaults = defaults
        self.makeProcess = makeProcess
    }

    deinit {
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
            .appendingPathComponent("miniconda3/envs/mega-asr/bin/python")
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
        // Dictation is local-only; use the already installed model cache.
        environment["HF_HUB_OFFLINE"] = "1"
        child.environment = environment
        return child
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
        transition(.starting, "Loading local Qwen model…")
        lastHeartbeat = Date()
        do {
            let child = try makeProcess()
            let stdout = Pipe()
            let stderr = Pipe()
            output = stdout
            errors = stderr
            child.standardInput = FileHandle.nullDevice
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
            transition(.failed, error.localizedDescription)
            // Missing configuration is not repairable by a restart loop.
            timer?.invalidate()
            timer = nil
        }
    }

    private func receive(_ data: Data, generation token: Int) {
        guard token == generation, process != nil, state != .stopping, !recoveringExit else { return }
        guard buffer.count + data.count <= 16_384 else {
            recover("Dictation sent an invalid status stream")
            return
        }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let event = try? JSONDecoder().decode(DictationEvent.self, from: line),
                  let next = State(rawValue: event.state),
                  [.starting, .ready, .recording, .transcribing, .recovering, .failed].contains(next) else {
                recover("Dictation sent an invalid status")
                return
            }
            lastHeartbeat = Date()
            if next == .failed {
                recover(String(event.message.prefix(180)))
                return
            } else {
                if healthySince == nil && next == .ready { healthySince = Date() }
                transition(next, String(event.message.prefix(180)))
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
        guard attempts < 3 else {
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

    private func transition(_ next: State, _ detail: String) {
        if state != next { stateSince = Date(); state = next }
        if message != detail { message = detail }
    }

    private func clearPipes() {
        output?.fileHandleForReading.readabilityHandler = nil
        errors?.fileHandleForReading.readabilityHandler = nil
        output = nil
        errors = nil
        buffer.removeAll(keepingCapacity: false)
    }
}

private struct DictationEvent: Decodable {
    let state: String
    let message: String
}

private enum DictationError: LocalizedError {
    case missingRuntime
    var errorDescription: String? {
        "Dictation needs the bundled runtime and the local mega-asr Python environment."
    }
}
