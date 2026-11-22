import AppKit
import Foundation
import SwiftUI

@MainActor
final class MomentumChatModel: ObservableObject {
    typealias Runner = (String, String, String?, @escaping MomentumChatBridge.ChatCompletion) throws -> (() -> Void)
    typealias Observer = ([String: Any], @escaping MomentumChatBridge.ObservationCompletion) throws -> (() -> Void)
    @Published private(set) var messages: [MomentumChatMessage] = []
    @Published private(set) var receipts: [MomentumToolReceipt] = []
    @Published private(set) var configured = false
    @Published private(set) var isSending = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var isObserving = false
    @Published private(set) var isPaused = false
    @Published private(set) var observation: MomentumObservation?
    @Published private(set) var observationError: String?
    @Published private(set) var error: String?
    @Published private(set) var unreadCount = 0
    @Published var draft = ""
    @Published private(set) var signInHelp: String?
    @Published private(set) var selection = MomentumSelection.defaultModel
    let account: MomentumAccountModel
    let phone = MomentumPhoneModel()
    @Published private(set) var sourceHealth: MomentumSourceHealth?
    @Published private(set) var isCheckingSources = false
    @Published private(set) var sourceError: String?
    @Published private(set) var personalRule: MomentumPersonalRule?
    private var healthCancel: (() -> Void)?
    private var healthGeneration = UUID()
    private var activeMode: String?
    private let runner: Runner?
    private let observer: Observer
    private let stateURL: URL?
    private var sendCancel: (() -> Void)?
    private var observationCancel: (() -> Void)?
    private var generation = UUID()
    private var observationGeneration = UUID()
    private var observerID = UUID().uuidString
    private var timer: Timer?
    private var notifications: [NSObjectProtocol] = []
    private var workspaceNotifications: [NSObjectProtocol] = []
    private weak var focus: FocusVaultAppModel?
    private var suspended = false
    private var started = false
    private var pendingID: String?
    private var pendingText: String?
    private var lastEventID: String?
    private var feedbackEventID: String?
    private var isVisible = false

    struct Saved: Codable {
        var paused: Bool
        var messages: [MomentumChatMessage]
        var pendingID: String?
        var pendingText: String?
        var lastEventID: String?
        var personalRule: MomentumPersonalRule?
        var selection: String?
    }

    init(stateURL: URL? = MomentumChatModel.defaultStateURL, runner: Runner? = nil, observer: Observer? = nil) {
        self.stateURL = stateURL
        self.account = MomentumAccountModel(stateDirectory: stateURL?.deletingLastPathComponent())
        self.runner = runner
        self.observer = observer ?? { input, completion in try MomentumChatBridge.observe(payload: input, completion: completion) }
        if let stateURL, let data = try? Data(contentsOf: stateURL), data.count <= 512 * 1_024,
           let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.messages.count <= 60,
           saved.messages.allSatisfy({ $0.text.count <= 12_000 && ["user", "assistant", "notice"].contains($0.role) }) {
            isPaused = saved.paused
            messages = saved.messages
            pendingID = saved.pendingID
            pendingText = saved.pendingText
            lastEventID = saved.lastEventID
            personalRule = saved.personalRule?.active == true ? saved.personalRule : nil
            selection = saved.selection.flatMap(MomentumSelection.init(rawValue:)) ?? .defaultModel
        }
        account.onWillConnect = { [weak self] in self?.cancelSend() }
        account.onConnectionChanged = { [weak self] in self?.refresh() }
        phone.onConversationChanged = { [weak self] in self?.refresh() }
    }

    deinit {
        timer?.invalidate()
        sendCancel?()
        observationCancel?()
        healthCancel?()
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        workspaceNotifications.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    nonisolated static var defaultStateURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Vaulty/Momentum/chat-ui.json")
    }

    var canSend: Bool { !account.isBusy && !isSending && !isRefreshing && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.utf16.count <= 2_000 }
    var canRetry: Bool { pendingID != nil && pendingText != nil && !isSending && !isRefreshing && !account.isBusy }
    var canSelectModel: Bool { !isSending && !isRefreshing && !account.isBusy }

    func selectModel(_ next: MomentumSelection) {
        guard canSelectModel, next != selection else { return }
        if next.subscription != selection.subscription { configured = false }
        selection = next
        persist()
        refresh()
    }

    func selectSubscription(_ next: MomentumSubscription) {
        guard next != selection.subscription else { return }
        selectModel(next == .codex ? .defaultModel : .sonnet)
    }
    var observationSummary: String {
        if isPaused { return "Paused · you can still chat" }
        if !started && observation == nil { return "Local observation not running" }
        if suspended { return "Mac asleep · no catch-up prompts" }
        guard let observation, observation.isFresh else { return observationError == nil ? "Starting local observation…" : "Observation unavailable · staying quiet" }
        if observation.snapshot?.console?.locked == true { return "Mac locked · staying quiet" }
        return "Observing locally · \(friendlyReason(observation.decision?.reason ?? "coverage_incomplete"))"
    }
    var signalSummary: String {
        guard let snapshot = observation?.snapshot else { return "Waiting for a real activity sample" }
        var items = [snapshot.foreground?.name ?? snapshot.foreground?.bundleId ?? "App unknown"]
        if let domain = snapshot.browser?.domain, snapshot.browser?.matchesForeground != false { items.append(domain) }
        if snapshot.console?.locked == nil { items.append("lock unknown") }
        if snapshot.call?.status == "unknown" { items.append("calls unknown") }
        return items.joined(separator: " · ")
    }

    private func friendlyReason(_ reason: String) -> String {
        let simple = reason.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return String(simple.prefix(100))
    }

    func start(focus: FocusVaultAppModel) {
        self.focus = focus
        guard !started else { return }
        started = true
        refresh()
        refreshSources()
        let center = NSWorkspace.shared.notificationCenter
        workspaceNotifications.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.sleep() }
        })
        workspaceNotifications.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.wake() }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        beginTimer()
    }

    private func beginTimer() {
        guard started, timer == nil, !isPaused, !suspended else { return }
        observe()
        let value = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.observe() }
        }
        RunLoop.main.add(value, forMode: .common)
        timer = value
    }

    func stop() {
        phone.stop(persist: false)
        publishNativeContext(paused: true)
        healthGeneration = UUID(); healthCancel?(); healthCancel = nil; isCheckingSources = false
        timer?.invalidate(); timer = nil
        cancelObservation()
        cancelSend()
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        workspaceNotifications.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        notifications = []; workspaceNotifications = []
        started = false
    }

    func sleep() {
        suspended = true
        publishNativeContext(paused: true)
        timer?.invalidate(); timer = nil
        cancelObservation()
        cancelSend()
    }
    func wake() {
        suspended = false
        observerID = UUID().uuidString
        beginTimer()
        refresh()
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if visible { unreadCount = 0; NSApp.dockTile.badgeLabel = nil }
    }

    func togglePaused() {
        isPaused.toggle()
        if isPaused {
            if activeMode == "proactive" { cancelSend() }
            publishNativeContext(paused: true)
            timer?.invalidate(); timer = nil
            cancelObservation()
        } else if started { observerID = UUID().uuidString; beginTimer() }
        persist()
    }

    func refresh() {
        guard !isSending, !isRefreshing, !suspended, !account.isBusy else { return }
        perform(mode: "history", text: nil, id: UUID().uuidString)
    }

    func send() {
        guard canSend else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingID = UUID().uuidString
        pendingText = text
        if let lastEventID, UUID(uuidString: lastEventID) != nil { feedbackEventID = lastEventID }
        draft = ""
        persist()
        perform(mode: "chat", text: text, id: pendingID!)
    }
    func retry() {
        guard canRetry, let pendingID, let pendingText else { return }
        perform(mode: "chat", text: pendingText, id: pendingID)
    }
    func cancelSend() {
        generation = UUID()
        sendCancel?(); sendCancel = nil
        isSending = false; isRefreshing = false; activeMode = nil
    }

    private func perform(mode: String, text: String?, id: String) {
        guard !isSending, !isRefreshing else { return }
        let token = UUID(); generation = token
        activeMode = mode
        if mode == "history" || mode == "status" { isRefreshing = true } else { isSending = true }
        error = nil
        do {
            let completion: MomentumChatBridge.ChatCompletion = { [weak self] result in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.sendCancel = nil; self.isSending = false; self.isRefreshing = false; self.activeMode = nil
                    switch result {
                    case let .success(raw):
                        do {
                            let value = try raw.validate(for: id)
                            let previous = Set(self.messages.map(\.id))
                            if value.ok || !value.messages.isEmpty || self.messages.isEmpty { self.messages = value.messages }
                            self.configured = value.configured
                            self.receipts = value.toolRuns
                            self.error = mode == "history" && !value.configured ? nil : value.error
                            if mode == "proactive" && value.error?.hasPrefix("Proactive message held:") == true { self.error = nil }
                            if value.ok && mode == "chat" { self.pendingID = nil; self.pendingText = nil }
                            let newAgentMessages = value.messages.filter { $0.role == "assistant" && !previous.contains($0.id) }
                            if !self.isVisible && !newAgentMessages.isEmpty {
                                self.unreadCount += newAgentMessages.count
                                NSApp.dockTile.badgeLabel = String(self.unreadCount)
                            }
                            self.persist()
                        } catch { self.error = error.localizedDescription }
                    case let .failure(error):
                        self.error = error is CancellationError ? nil : error.localizedDescription
                    }
                }
            }
            if let runner {
                sendCancel = try runner(id, mode, text, completion)
            } else {
                sendCancel = try MomentumChatBridge.chat(id: id, mode: mode, text: text, selection: selection, stateDirectory: stateURL?.deletingLastPathComponent(), completion: completion)
            }
        } catch {
            isSending = false; isRefreshing = false
            self.error = error.localizedDescription
        }
    }

    func observe() {
        guard !isPaused, !suspended, !isObserving else { return }
        let token = UUID(); observationGeneration = token
        isObserving = true
        var payload = nativePayload(paused: false)
        publishNativeContext(paused: false)
        let sentFeedback = feedbackEventID
        if let sentFeedback { payload["feedback"] = ["eventId": sentFeedback, "status": "acknowledged"] }
        do {
            observationCancel = try observer(payload) { [weak self] result in
                Task { @MainActor in
                    guard let self, self.observationGeneration == token else { return }
                    self.isObserving = false; self.observationCancel = nil
                    switch result {
                    case let .success(value):
                        guard value.ok, value.isFresh else { self.observationError = "Stale activity sample"; return }
                        self.observation = value; self.observationError = nil
                        if self.feedbackEventID == sentFeedback { self.feedbackEventID = nil; self.persist() }
                        if self.configured && !self.isSending && !self.isRefreshing && !self.isPaused && !self.account.isBusy,
                           value.decision?.mayInitiate == true, let eventID = value.decision?.eventId,
                           !eventID.isEmpty, eventID != self.lastEventID {
                            self.lastEventID = eventID
                            self.persist()
                            self.perform(mode: "proactive", text: nil, id: eventID)
                        }
                    case let .failure(error): self.observationError = error.localizedDescription
                    }
                }
            }
        } catch { isObserving = false; observationError = error.localizedDescription }
    }

    private func nativePayload(paused: Bool) -> [String: Any] {
        let phase = focus.map { String(describing: $0.sessionPhase) } ?? "ready"
        let rule = personalRule?.active == true ? personalRule : nil
        var payload: [String: Any] = ["observerId": observerID, "paused": paused,
            "focus": ["phase": phase, "intention": String((rule?.intention ?? focus?.intention ?? "").prefix(100))]]
        if let rule {
            payload["explicitFocusUntil"] = ISO8601DateFormatter().string(from: rule.until)
            payload["allowPersonalNudges"] = true
            payload["youtubeIsDistraction"] = rule.youtubeIsDistraction
            if let until = rule.callFreeUntil, until > Date() { payload["callFreeUntil"] = ISO8601DateFormatter().string(from: until) }
        }
        return payload
    }

    private func publishNativeContext(paused: Bool) {
        guard let stateURL else { return }
        do {
            let folder = stateURL.deletingLastPathComponent().appendingPathComponent("Activity")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let path = folder.appendingPathComponent("native-state.json")
            let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
                "observedAt": ISO8601DateFormatter().string(from: Date()), "request": nativePayload(paused: paused)])
            try data.write(to: path, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        } catch { observationError = "Native focus/rule state could not be published; automatic prompts remain held." }
    }

    @discardableResult
    func beginPersonalRule(intention: String, minutes: Int, youtubeIsDistraction: Bool, noCall: Bool) -> Bool {
        let text = intention.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= 100, (1...240).contains(minutes), youtubeIsDistraction else { return false }
        let until = Date().addingTimeInterval(TimeInterval(minutes * 60))
        personalRule = MomentumPersonalRule(intention: text, until: until, youtubeIsDistraction: true, callFreeUntil: noCall ? until : nil)
        persist(); publishNativeContext(paused: isPaused || suspended)
        if started { observe() }
        return true
    }

    func endPersonalRule() {
        personalRule = nil
        if activeMode == "proactive" { cancelSend() }
        cancelObservation(); persist(); publishNativeContext(paused: isPaused || suspended)
        if started { observe() }
    }

    func refreshSources() {
        guard !isCheckingSources, !suspended else { return }
        isCheckingSources = true; sourceError = nil
        let token = UUID(); healthGeneration = token
        let directory = stateURL?.deletingLastPathComponent().appendingPathComponent("Activity")
        do {
            healthCancel = try MomentumChatBridge.sourceHealth(stateDirectory: directory) { [weak self] result in
                Task { @MainActor in
                    guard let self, token == self.healthGeneration else { return }
                    self.isCheckingSources = false; self.healthCancel = nil
                    switch result {
                    case let .success(value): self.sourceHealth = value; self.sourceError = nil
                    case .failure: self.sourceError = "Sources could not be checked. No unavailable signal is treated as free time."
                    }
                }
            }
        } catch { isCheckingSources = false; sourceError = "Source helper could not start. Reopen the current packaged Vaulty build." }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(url) }
    }

    private func cancelObservation() {
        observationGeneration = UUID()
        observationCancel?(); observationCancel = nil; isObserving = false
    }

    func connectOpenAI() {
        NotificationCenter.default.post(name: Notification.Name("VaultyOpenOpenAISettings"), object: nil)
    }

    func copySignInCommand() {
        do {
            let command = try MomentumChatBridge.signInCommand()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            signInHelp = "Sign-in command copied. Paste it into Terminal and follow OpenAI’s sign-in, then return here. No credentials are copied from Hermes."
        } catch { self.error = error.localizedDescription }
    }

    private func persist() {
        guard let stateURL else { return }
        do {
            let folder = stateURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(Saved(paused: isPaused, messages: messages, pendingID: pendingID, pendingText: pendingText, lastEventID: lastEventID, personalRule: personalRule, selection: selection.rawValue))
            try data.write(to: stateURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        } catch { self.error = "Momentum could not save its local state." }
    }
}
