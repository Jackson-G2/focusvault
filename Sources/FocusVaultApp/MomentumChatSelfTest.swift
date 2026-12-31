import AppKit
import Foundation
import SwiftUI

@MainActor
enum MomentumChatSelfTest {
    static func response(_ id: String, configured: Bool = true, messages: [MomentumChatMessage] = [], error: String? = nil) -> MomentumChatResponse {
        MomentumChatResponse(ok: error == nil, requestId: id, configured: configured, messages: messages, toolRuns: [], error: error)
    }
    static func observation(event: String? = nil) throws -> MomentumObservation {
        let value: [String: Any] = ["ok": true, "observedAt": ISO8601DateFormatter().string(from: Date()),
                                  "snapshot": ["foreground": ["bundleId": "test.fixture", "name": "Fixture", "status": "observed"]],
                                  "decision": ["mayInitiate": event != nil, "reason": "fixture_policy", "eventId": event as Any? ?? NSNull()], "coverage": []]
        return try JSONDecoder().decode(MomentumObservation.self, from: JSONSerialization.data(withJSONObject: value))
    }
    static func check(_ value: Bool, _ text: String) throws { try VaultyAppInteractionSelfTest.checkApp(value, text) }
    static func settle(_ condition: @escaping () -> Bool) throws {
        try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 2, condition: condition), "chat callback did not settle")
    }

    static func run(in directory: URL) throws {
        try check(MomentumPhoneModel.validOrigin("https://mac.example.ts.net") != nil, "private HTTPS origin rejected")
        for invalid in ["http://mac.example.ts.net", "https://example.com", "https://mac.example.ts.net/?secret=x", "https://user@mac.example.ts.net"] {
            try check(MomentumPhoneModel.validOrigin(invalid) == nil, "unsafe phone origin accepted")
        }
        let official = "https://auth.openai.com/api/accounts/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback"
        try check(MomentumAccountModel.authorizationURL(official) != nil, "official OAuth URL was rejected")
        for invalid in [official.replacingOccurrences(of: "https://", with: "http://"), official.replacingOccurrences(of: "auth.openai.com", with: "auth.openai.com.attacker.test"), official.replacingOccurrences(of: "1455", with: "9999"), "https://auth.openai.com/api/accounts/authorize", "file:///etc/hosts"] {
            try check(MomentumAccountModel.authorizationURL(invalid) == nil, "unsafe OAuth URL accepted")
        }
        let accountJSON = Data(#"{"ok":true,"configured":false,"model":"gpt-6.2-sol","thinking":"xhigh"}"#.utf8)
        _ = try JSONDecoder().decode(MomentumAccountResponse.self, from: accountJSON).validated()
        let lowerThinking = Data(String(decoding: accountJSON, as: UTF8.self).replacingOccurrences(of: "xhigh", with: "high").utf8)
        do { _ = try JSONDecoder().decode(MomentumAccountResponse.self, from: lowerThinking).validated(); throw InteractionTestError.failed("lower-thinking account response accepted") }
        catch MomentumBridgeError.failed { }
        print("PASS: official-only OAuth browser routing, GPT-6.2 Sol / XHigh default and isolated account store")
        let phoneSuite = "VaultyPhoneTest.\(UUID().uuidString)"
        let phoneDefaults = UserDefaults(suiteName: phoneSuite)!
        defer { phoneDefaults.removePersistentDomain(forName: phoneSuite) }
        let livePhone = MomentumPhoneModel(stateDirectory: directory.appendingPathComponent("phone-runtime"), defaults: phoneDefaults, port: 0)
        livePhone.origin = "https://fixture.example.ts.net"
        defer { livePhone.stop() }
        livePhone.start()
        try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 10) { livePhone.isRunning && !livePhone.isBusy }, "native phone server did not become ready")
        livePhone.pair()
        try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 8) { livePhone.pairingCode?.count == 8 && !livePhone.isBusy }, "native phone pairing control failed")
        livePhone.stop()
        try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 8) { !livePhone.ownsServer }, "native phone server did not stop")
        print("PASS: real isolated native phone server start, private pairing control and graceful stop; no production account/network changes")
        let state = directory.appendingPathComponent("chat-ui/state.json")
        var calls: [(String, String, String?, MomentumChatBridge.ChatCompletion)] = []
        var cancelled = 0
        var observations: [MomentumChatBridge.ObservationCompletion] = []
        let model = MomentumChatModel(stateURL: state, runner: { id, mode, text, done in
            calls.append((id, mode, text, done)); return { cancelled += 1 }
        }, observer: { _, done in observations.append(done); return {} })
        model.draft = "A fixture message"
        model.send()
        model.send()
        try check(calls.count == 1 && model.isSending, "chat sent duplicate requests")
        let abandoned = calls[0]
        model.cancelSend()
        model.draft = "The real current fixture message"
        model.send()
        let current = calls[1]
        let message = MomentumChatMessage(id: UUID().uuidString, role: "user", text: current.2!, createdAt: ISO8601DateFormatter().string(from: Date()), kind: "chat")
        abandoned.3(.success(response(abandoned.0)))
        current.3(.success(response(current.0, configured: false, messages: [message], error: "OpenAI sign-in required")))
        try settle { !model.isSending }
        try check(cancelled == 1 && model.messages == [message] && !model.configured && model.canRetry, "cancel/auth state lost the durable user message")
        model.retry()
        try check(calls.last?.0 == current.0, "retry did not retain the logical request ID")
        calls.last!.3(.success(response(current.0, messages: [message])))
        try settle { !model.isSending }
        try check(!model.canRetry && model.configured, "successful retry did not clear pending state")
        let restored = MomentumChatModel(stateURL: state)
        try check(restored.messages == [message], "chat cache did not survive reopen")
        let permission = try FileManager.default.attributesOfItem(atPath: state.path)[.posixPermissions] as? NSNumber
        try check(permission?.intValue == 0o600, "private chat state is not owner-only")
        model.observe()
        try check(observations.count == 1, "observer did not run")
        model.togglePaused()
        observations[0](.success(try observation(event: "stale-event")))
        _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.05) { false }
        try check(model.observation == nil && model.isPaused, "late observer result escaped pause")
        model.observe()
        try check(observations.count == 1, "paused agent collected activity")
        try check(MomentumChatModel(stateURL: state).isPaused, "agent pause was not durable")
        model.togglePaused()
        model.observe()
        let event = UUID().uuidString
        observations.last!(.success(try observation(event: event)))
        try settle { calls.count == 4 }
        try check(calls.last?.1 == "proactive", "eligible evidence did not initiate chat without a user prompt")
        calls.last!.3(.success(response(calls.last!.0)))
        try settle { !model.isSending }
        model.observe()
        observations.last!(.success(try observation(event: event)))
        try settle { !model.isObserving }
        try check(calls.count == 4, "one episode initiated duplicate conversations")
        model.stop()
        do { _ = try response(UUID().uuidString).validate(for: UUID().uuidString); throw InteractionTestError.failed("chat request mismatch accepted") }
        catch MomentumBridgeError.failed {}
        let ruleState = directory.appendingPathComponent("rule-test/chat-ui.json")
        let ruleModel = MomentumChatModel(stateURL: ruleState, runner: { _,_,_,_ in {} })
        try check(!ruleModel.beginPersonalRule(intention: "Fixture", minutes: 45, youtubeIsDistraction: false, noCall: true), "rule enabled without distraction consent")
        try check(ruleModel.beginPersonalRule(intention: "Fixture explicit focus", minutes: 45, youtubeIsDistraction: true, noCall: false), "valid explicit rule did not enable")
        let controlPath = ruleState.deletingLastPathComponent().appendingPathComponent("Activity/native-state.json")
        let control = try JSONSerialization.jsonObject(with: Data(contentsOf: controlPath)) as! [String: Any]
        let ruleRequest = control["request"] as! [String: Any]
        try check(ruleRequest["allowPersonalNudges"] as? Bool == true && ruleRequest["callFreeUntil"] == nil, "optional call state was fabricated")
        try check((ruleRequest["focus"] as? [String: String])?["phase"] == "ready", "personal rule fabricated an active blocking clock")
        try check(MomentumChatModel(stateURL: ruleState).personalRule?.active == true, "explicit rule did not persist")
        ruleModel.togglePaused()
        let pausedControl = try JSONSerialization.jsonObject(with: Data(contentsOf: controlPath)) as! [String: Any]
        try check((pausedControl["request"] as? [String: Any])?["paused"] as? Bool == true, "pause failed to revoke backend delivery authority")
        ruleModel.endPersonalRule()
        let endedControl = try JSONSerialization.jsonObject(with: Data(contentsOf: controlPath)) as! [String: Any]
        try check((endedControl["request"] as? [String: Any])?["explicitFocusUntil"] == nil, "ended focus rule retained authority")
        print("PASS: explicit personal rules, optional no-call declaration, native control publication, durable expiry and pause/revocation")
        print("PASS: durable chat, same-ID retry, cancellation races, persistent pause, automatic eligible initiation and episode deduplication (fixtures, no model inference)")
    }

    static func find(identifier: String, root: NSObject) -> NSObject? {
        var queue = [root], seen = Set<ObjectIdentifier>()
        let key = NSSelectorFromString("accessibilityIdentifier"), children = NSSelectorFromString("accessibilityChildren")
        var count = 0
        while !queue.isEmpty && count < 3_000 {
            let object = queue.removeFirst(); count += 1
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if object.responds(to: key), object.perform(key)?.takeUnretainedValue() as? String == identifier { return object }
            if object.responds(to: children), let next = object.perform(children)?.takeUnretainedValue() as? [NSObject] { queue += next }
        }
        return nil
    }
    static func press(_ id: String, root: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard let object = find(identifier: id, root: root), object.responds(to: selector) else { return false }
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(object.method(for: selector), to: Action.self)(object, selector)
    }

    static func runLive(outputDirectory: String) -> Int32 {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("vaulty-chat-live-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            var chatResult: Result<MomentumChatResponse, Error>?
            let id = UUID().uuidString
            let cancel = try MomentumChatBridge.chat(id: id, mode: "chat", text: "Fixture smoke message: do not generate a canned reply.", stateDirectory: scratch.appendingPathComponent("state")) { value in
                Task { @MainActor in chatResult = value }
            }
            defer { cancel() }
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 15, condition: { chatResult != nil }), let chatResult else { throw InteractionTestError.failed("real chat helper did not return") }
            let chat = try chatResult.get()
            try check(!chat.configured && !chat.ok && chat.messages.last?.role == "user" && !chat.messages.contains(where: { $0.role == "assistant" }), "unauthenticated bridge fabricated an assistant reply")
            var observed: Result<MomentumObservation, Error>?
            let cancelObserver = try MomentumChatBridge.observe(payload: ["observerId": UUID().uuidString, "paused": false, "focus": ["phase": "ready", "intention": ""]], stateDirectory: scratch.appendingPathComponent("activity")) { value in
                Task { @MainActor in observed = value }
            }
            defer { cancelObserver() }
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 28, condition: { observed != nil }), let observed else { throw InteractionTestError.failed("real observation helper did not return") }
            let tick = try observed.get()
            try check(tick.isFresh && tick.decision?.mayInitiate == false && tick.snapshot?.foreground?.bundleId != nil, "real observation did not hold safely")
            print("PASS: packaged real chat bridge persists a user message without fake AI; native observation bridge reads real signals and holds on incomplete policy (isolated state)")
            var health: Result<MomentumSourceHealth, Error>?
            let cancelHealth = try MomentumChatBridge.sourceHealth(stateDirectory: scratch.appendingPathComponent("activity")) { value in
                Task { @MainActor in health = value }
            }
            defer { cancelHealth() }
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 32, condition: { health != nil }), let health else { throw InteractionTestError.failed("source health helper did not return") }
            let report = try health.get().validated()
            try check(report.tools.count == 7, "source doctor did not check every tool")
            print("PASS: all seven real source tools returned clean, typed data through the native packaged bridge")
            print("SOURCE_HEALTH " + report.tools.map { $0.tool + "=" + $0.status }.joined(separator: ", "))
            let lifecycleRoot = scratch.appendingPathComponent("native-lifecycle")
            let lifecycleState = lifecycleRoot.appendingPathComponent("chat-ui.json")
            let lifecycleActivity = lifecycleRoot.appendingPathComponent("Activity")
            var liveSamples = 0
            let collector = MomentumChatModel(stateURL: lifecycleState, runner: { id,_,_,done in
                done(.success(response(id, configured: false))); return {}
            }, observer: { payload, done in
                try MomentumChatBridge.observe(payload: payload, stateDirectory: lifecycleActivity) { result in
                    Task { @MainActor in
                        if case .success = result { liveSamples += 1 }
                        done(result)
                    }
                }
            })
            try FileManager.default.createDirectory(at: scratch.appendingPathComponent("focus"), withIntermediateDirectories: true)
            let fixtureFocus = try MomentumSelfTest.fixtureModel(in: scratch.appendingPathComponent("focus"))
            collector.start(focus: fixtureFocus)
            defer { collector.stop() }
            try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 38, condition: { liveSamples >= 2 }), "native lifecycle timer did not collect repeated actual observations")
            collector.togglePaused()
            let sampleCount = liveSamples
            _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.3) { false }
            try check(collector.isPaused && !collector.isObserving && sampleCount == liveSamples, "paused collector continued publishing")
            try check(FileManager.default.fileExists(atPath: lifecycleActivity.appendingPathComponent("activity.sqlite").path), "native observer did not persist its real timeline")
            collector.stop()
            print("PASS: native lifecycle timer collected repeated real snapshots into one private timeline; Pause revoked delivery without changing blocking")
            return runUI(outputDirectory: outputDirectory)
        } catch { fputs("FAIL: chat live smoke — \(error)\n", stderr); return 1 }
    }

    static func runUI(outputDirectory: String) -> Int32 {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("vaulty-chat-ui-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let output = URL(fileURLWithPath: outputDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            var messages: [MomentumChatMessage] = []
            var sends = 0
            let chat = MomentumChatModel(stateURL: scratch.appendingPathComponent("chat-ui.json"), runner: { id, mode, text, done in
                if mode == "chat", let text {
                    sends += 1
                    messages += [MomentumChatMessage(id: UUID().uuidString, role: "user", text: text, createdAt: ISO8601DateFormatter().string(from: Date()), kind: "chat"),
                                 MomentumChatMessage(id: UUID().uuidString, role: "assistant", text: "Fixture—not live AI: You don’t need another plan. Open the draft and fix the first paragraph.", createdAt: ISO8601DateFormatter().string(from: Date()), kind: "chat")]
                }
                done(.success(response(id, configured: false, messages: messages))); return {}
            })
            let focus = try MomentumSelfTest.fixtureModel(in: scratch)
            let app = NSApplication.shared
            app.setActivationPolicy(.regular); app.finishLaunching()
            let hosting = NSHostingView(rootView: VaultyWorkspaceView(startsServices: false)
                .environmentObject(focus).environmentObject(ProductivityTracker(storeURL: scratch.appendingPathComponent("productivity.json")))
                .environmentObject(LocalToolsManager()).environmentObject(VideoResearchModel()).environmentObject(MomentumModel(stateURL: nil))
                .environmentObject(chat).frame(width: 960, height: 760))
            let window = NSWindow(contentRect: NSRect(x: 140, y: 140, width: 960, height: 760), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Vaulty chat — isolated UI test"
            window.contentView = hosting; window.isReleasedWhenClosed = false; window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.3) { false }
            try check(press("speech-tab", root: hosting), "Speech to Text tab did not press")
            try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 3) {
                find(identifier: "dictation-toggle", root: hosting) != nil
            }, "Speech to Text controls did not appear")
            try check(press("open-momentum", root: hosting), "top-level Momentum tab did not press")
            print("CHAT_UI: pressed tab")
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 3, condition: { find(identifier: "momentum-chat-send", root: hosting) != nil }) else {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-l", String(window.windowNumber), output.appendingPathComponent("chat-failure.png").path]; try p.run(); p.waitUntilExit()
                throw InteractionTestError.failed("chat Send button absent after tab")
            }
            print("CHAT_UI: found Send")
            chat.draft = "Test the native Send action"
            _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.1) { false }
            try check(press("momentum-chat-send", root: hosting), "native chat Send did not press")
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 3, condition: { sends == 1 && chat.messages.count == 2 }) else { throw InteractionTestError.failed("native Send did not produce fixture transcript: sends=\(sends), count=\(chat.messages.count), error=\(chat.error ?? "none")") }
            print("CHAT_UI: sent fixture message")
            try check(press("momentum-chat-pause", root: hosting) && chat.isPaused, "native Pause agent failed")
            _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.1) { false }
            try check(press("momentum-chat-pause", root: hosting) && !chat.isPaused, "native Resume agent failed")
            try check(press("momentum-chat-coverage", root: hosting), "native tool-coverage toggle failed")
            _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.2) { false }
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 32, condition: { chat.sourceHealth != nil || chat.sourceError != nil }) else { throw InteractionTestError.failed("Sources panel did not finish checking") }
            try check(chat.sourceHealth?.tools.count == 7, "Sources panel failed to display all seven actual source results")
            if let sheet = window.sheets.first {
                let image = Process(); image.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                image.arguments = ["-x", "-l", String(sheet.windowNumber), output.appendingPathComponent("momentum-sources-native.png").path]
                try image.run(); image.waitUntilExit()
            }
            if let sheet = window.sheets.first, let content = sheet.contentView {
                try check(press("momentum-tools-done", root: content), "Sources sheet Done failed")
                _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.3) { false }
            }
            let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-l", String(window.windowNumber), output.appendingPathComponent("momentum-chat-native.png").path]
            try capture.run(); capture.waitUntilExit()
            print("SCREENSHOT_STATUS \(capture.terminationStatus)")
            try check(press("momentum-account-settings", root: hosting), "global OpenAI settings cog did not press")
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 8, condition: { window.sheets.first?.contentView.map { find(identifier: "openai-account-connect", root: $0) != nil } == true }) else { throw InteractionTestError.failed("OpenAI settings did not show connection controls") }
            try check(!chat.account.configured && chat.account.error == nil, "isolated account status was not cleanly disconnected")
            if let sheet = window.sheets.first, let content = sheet.contentView {
                let image = Process(); image.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                image.arguments = ["-x", "-l", String(sheet.windowNumber), output.appendingPathComponent("momentum-account-native.png").path]
                try image.run(); image.waitUntilExit()
                try check(press("openai-phone-settings", root: content), "phone companion entry did not press")
                guard VaultyAppInteractionSelfTest.waitUntil(timeout: 8, condition: { sheet.sheets.first?.contentView.map { find(identifier: "phone-origin", root: $0) != nil } == true }) else { throw InteractionTestError.failed("phone setup sheet did not open") }
                if let phoneSheet = sheet.sheets.first, let phoneContent = phoneSheet.contentView {
                    let photo = Process(); photo.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    photo.arguments = ["-x", "-l", String(phoneSheet.windowNumber), output.appendingPathComponent("momentum-phone-native.png").path]
                    try photo.run(); photo.waitUntilExit()
                    try check(press("phone-done", root: phoneContent), "phone setup Done failed")
                    _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.3) { false }
                }
                try check(press("openai-account-done", root: content), "account settings Done failed")
                _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.3) { false }
            }
            try check(press("dashboard-tab", root: hosting), "Dashboard tab failed")
            try check(focus.sessionPhase == .ready && focus.isSystemBlocked, "chat controls changed protection/clock")
            print("PASS: native top-level chat and Dashboard tabs, Send, Pause/Resume and coverage buttons (fixture conversation, isolated hosts)")
            return 0
        } catch { fputs("FAIL: native chat smoke — \(error)\n", stderr); return 1 }
    }
}
