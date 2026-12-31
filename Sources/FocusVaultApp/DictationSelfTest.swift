import SwiftUI
import SQLite3

@MainActor
enum DictationSelfTest {
    static func run(directory: String) -> Int32 {
        do {
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let suite = "Vaulty.DictationTest.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let library = DictationLibrary(directory: root.appendingPathComponent(UUID().uuidString))
            try checkWaveform()
            let fixture = root.appendingPathComponent("dictation-fixture.py")
            try Data("""
            import json, signal, sys, time
            if sys.argv[1] == 'ignore': signal.signal(signal.SIGTERM, signal.SIG_IGN)
            print(json.dumps({'state':'ready','message':'Fixture ready'}), flush=True)
            if sys.argv[1] == 'crash': sys.exit(1)
            if sys.argv[1] == 'bar':
                for line in sys.stdin:
                    if line.strip() in ('start', 'pad-start'):
                        print(json.dumps({'state':'recording','message':'Listening','pad':line.strip() == 'pad-start'}), flush=True)
                        print(json.dumps({'level':0.7}), flush=True)
                    elif line.strip() in ('finish', 'pad-finish'):
                        print(json.dumps({'state':'transcribing','message':'Transcribing locally'}), flush=True)
                        print(json.dumps({'transcript':'The meeting starts at ten.', 'seconds':3.2,'pad':line.strip() == 'pad-finish'}), flush=True)
                        print(json.dumps({'state':'ready','message':'Use the floating bar in other apps.'}), flush=True)
                    elif line.strip() == 'pad-cancel':
                        print(json.dumps({'state':'ready','message':'Use the floating bar in other apps.'}), flush=True)
            while True:
                time.sleep(0.2)
                if sys.argv[1] != 'silent':
                    print(json.dumps({'state':'ready','message':'Fixture ready','heartbeat':True}), flush=True)
            """.utf8).write(to: fixture)
            var standalone: StandaloneWhisperFlow.Status = .running
            func controller(_ mode: String = "normal") -> DictationController {
                DictationController(defaults: defaults, library: library, standaloneProbe: { standalone }, makeProcess: {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    process.arguments = [fixture.path, mode]
                    return process
                })
            }
            let external = controller()
            external.refreshStandalone()
            try require(external.standaloneRunning && external.process == nil && external.barMode == .hidden,
                        "Standalone presence must not show a recording or start another worker")
            standalone = .listening
            external.refreshStandalone()
            try require(external.barMode == .standalone && external.state == .off && external.process == nil,
                        "Standalone Fn input did not surface independently of Vaulty capture")
            let indicator = DictationBarButton(frame: NSRect(x: 0, y: 0, width: 132, height: 44))
            indicator.controller = external
            indicator.update(external.barMode)
            try require(!indicator.accessibilityPerformPress() && indicator.accessibilityRole() == .staticText,
                        "Standalone activity must not expose another Record button")
            standalone = .running
            external.refreshStandalone()
            try require(external.barMode == .hidden, "Releasing Fn left an idle overlay")
            try checkStandaloneMeter(external, in: root)
            try require(external.useFn, "A new setup should prefer Fn even with a standalone launcher installed")
            defaults.set(true, forKey: DictationController.preferenceKey)
            external.restoreEnabledState()
            try require(external.state == .failed && external.process == nil, "Restored a second Fn listener")
            external.useFn = false
            external.stop()
            standalone = .absent
            let normal = controller()
            normal.restoreEnabledState()
            try require(normal.state == .off && normal.process == nil, "Off must not load a model")
            normal.start()
            try require(wait(8) { normal.state == .ready }, "Worker did not become ready")
            let firstPID = normal.process!.processIdentifier
            normal.start()
            try require(normal.process?.processIdentifier == firstPID, "Start duplicated worker")
            normal.stop()
            try require(wait(5) { normal.state == .off && normal.process == nil }, "Stop did not confirm exit")
            normal.start()
            try require(wait(5) { normal.state == .ready }, "Restart not ready")
            try require(normal.process?.processIdentifier != firstPID, "Restart reused old worker")
            normal.stop()
            try require(wait(5) { normal.process == nil }, "Restarted worker did not exit")

            let bar = controller("bar")
            bar.start()
            try require(wait(5) { bar.state == .ready }, "Bar fixture never became ready")
            standalone = .listening
            bar.refreshStandalone()
            try require(bar.barMode == .standalone && bar.state == .ready, "Standalone activity replaced Vaulty's state")
            standalone = .absent
            bar.refreshStandalone()
            try require(bar.barMode == .ready, "Worker exit did not restore the clickable bar")
            let button = DictationBarButton(frame: NSRect(x: 0, y: 0, width: 132, height: 44))
            button.controller = bar
            func mouse(_ type: NSEvent.EventType, at time: Double) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: time,
                                   windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            button.mouseDown(with: mouse(.leftMouseDown, at: 1))
            try require(wait(3) { bar.state == .recording && bar.level == 0.7 }, "Press did not reach worker or update the meter")
            button.mouseUp(with: mouse(.leftMouseUp, at: 2))
            try require(wait(3) { bar.state == .ready && library.entries.count == 1 }, "Release did not save the transcript")
            bar.saveHistory = false
            button.mouseDown(with: mouse(.leftMouseDown, at: 3))
            button.mouseUp(with: mouse(.leftMouseUp, at: 3.1))
            try require(wait(3) { bar.state == .recording }, "Second press did not start")
            button.mouseDown(with: mouse(.leftMouseDown, at: 5))
            button.mouseUp(with: mouse(.leftMouseUp, at: 5.1))
            try require(wait(3) { bar.state == .ready }, "Second release did not finish")
            try require(library.entries.count == 1, "Paused history retained a transcript")
            try require(bar.draft.isEmpty, "A floating bar transcript leaked into the draft")
            bar.draft = "Note:"
            bar.send(.padStart)
            try require(wait(3) { bar.recordingToPad && bar.level == 0.7 }, "Record did not reach the pad")
            bar.send(.padCancel)
            try require(wait(3) { bar.state == .ready && !bar.recordingToPad } && bar.draft == "Note:", "Cancel changed the draft")
            bar.send(.padStart)
            try require(wait(3) { bar.recordingToPad }, "Second pad recording did not start")
            bar.send(.padFinish)
            try require(wait(3) { bar.state == .ready && bar.draft == "Note: The meeting starts at ten." }, "Finish did not append to the draft")
            try require(library.entries.count == 1, "Pad ignored paused history")
            try preview(controller: bar, in: root, name: "speech-ready.png")
            bar.stop()
            try require(wait(5) { bar.process == nil }, "Bar worker failed to exit")
            bar.saveHistory = true
            try require(library.setWord("my signature", replacement: "From Vaulty"), "Dictionary save failed")
            let saved = DictationLibrary(directory: library.directory)
            try require(saved.entries.first?.model == .cohere && saved.dictionary["my signature"] == "From Vaulty",
                        "History or dictionary failed to persist")
            let journal = root.appendingPathComponent(UUID().uuidString)
            var database: OpaquePointer?
            try require(sqlite3_open(journal.path, &database) == SQLITE_OK, "Could not open fixture journal")
            let schema = "CREATE TABLE utterances(id INTEGER PRIMARY KEY, pasted TEXT, saved_at TEXT);"
                       + "INSERT INTO utterances VALUES(7, 'Bring the notebook.', '2026-01-01 10:00:00')"
            let created = sqlite3_exec(database, schema, nil, nil, nil)
            sqlite3_close(database)
            try require(created == SQLITE_OK && library.importHistory(from: journal) == 1, "History import failed")
            try require(library.importHistory(from: journal) == 0 && library.entries.count == 2, "Import duplicated transcripts")
            standalone = .running
            external.refreshStandalone()
            try preview(controller: external, in: root, name: "speech-preview.png")
            library.remove(library.entries[0].id)
            try require(library.entries.count == 1, "Delete failed")
            library.remove()
            try require(DictationLibrary(directory: library.directory).entries.isEmpty, "Clear did not persist")

            // Simulate a global hold and release on the fixture pipe, never through the real keyboard.
            standalone = .absent
            defaults.set(true, forKey: "Vaulty.speech.fn")
            defaults.set(true, forKey: DictationController.preferenceKey)
            let fn = controller("bar")
            fn.restoreEnabledState()
            fn.restoreEnabledState()
            try require(wait(5) { fn.state == .ready } && fn.useFn && fn.barMode == .hidden,
                        "Fn should start with Vaulty without an idle bar")
            fn.send(.start)
            try require(wait(3) { fn.barMode == .recording }, "Fn hold did not show the indicator")
            indicator.controller = fn
            indicator.update(fn.barMode)
            try require(!fn.acceptsBarInput && !indicator.accessibilityPerformPress() && indicator.accessibilityRole() == .staticText,
                        "Fn indicator must be passive")
            fn.send(.finish)
            try require(wait(3) { fn.state == .ready && library.entries.count == 1 } && fn.barMode == .hidden,
                        "Fn release did not save to history and hide the indicator")
            try require(fn.draft.isEmpty && DictationLibrary(directory: library.directory).entries.first?.text == "The meeting starts at ten.",
                        "Fn should save the transcript without writing to an in-app draft")
            fn.stop()
            try require(wait(5) { fn.process == nil }, "Fn fixture did not stop")

            let stubborn = controller("ignore")
            stubborn.start()
            try require(wait(5) { stubborn.state == .ready }, "Stubborn fixture not ready")
            stubborn.stop()
            try require(stubborn.state == .stopping, "Off was reported before process exit")
            try require(wait(7) { stubborn.state == .off }, "Owned unresponsive worker not drained")

            let crashing = controller("crash")
            let silent = controller("silent")
            silent.start()
            try require(wait(5) { silent.state == .ready }, "Silent fixture not ready")
            let clock = Date()
            for tick in 1...5 { silent.checkHealth(at: clock.addingTimeInterval(Double(tick) * 5)) }
            try require(silent.state == .recovering, "Heartbeat loss did not trigger recovery")
            silent.stop()
            try require(wait(5) { silent.state == .off }, "Stop during recovery did not drain worker")
            _ = wait(3) { silent.process != nil }
            try require(silent.process == nil, "Cancelled retry launched a stale worker")
            crashing.start()
            try require(wait(25) { crashing.state == .failed && crashing.process == nil }, "Crash loop did not stop after bounded retries")
            crashing.stop()
            try require(crashing.state == .off, "Stop did not cancel recovery")
            print("PASS dictation: Fn startup and history, passive indicator, standalone exclusion, hold and click controls, waveform and meter, import, dictionary, stop/restart and bounded recovery")
            return 0
        } catch {
            fputs("FAIL dictation: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func checkWaveform() throws {
        var envelope = VoiceEnvelope()
        envelope.update(0.8, at: 0)
        try require(envelope.value(at: 0.03) > 0 && envelope.value(at: 0.03) < 0.8, "Meter jumps to peak")
        envelope.update(0, at: 0.1)
        try require(envelope.value(at: 0.05) == 0.8 && envelope.value(at: 0.2) == 0, "Meter lost the peak or the silence")
        envelope.update(1, at: 0.25)
        try require(envelope.value(at: 1) == 0, "Missing input left a frozen peak")
        for index in 0..<17 {
            let quiet = DictationBarFace.height(index, mode: .recording, time: 0, level: 0)
            let loud = DictationBarFace.height(index, mode: .recording, time: 0, level: 1)
            try require(quiet < loud && loud <= 22, "Microphone level did not drive the waveform")
            try require(DictationBarFace.height(index, mode: .standalone, time: 3, level: 0) == quiet &&
                        DictationBarFace.height(index, mode: .standalone, time: 7, level: 1) == loud,
                        "Standalone waveform invented speech or ignored the actual level")
        }
        let screens = [CGRect(x: 0, y: 0, width: 1200, height: 900), CGRect(x: 0, y: -700, width: 900, height: 700),
                       CGRect(x: 1200, y: -100, width: 700, height: 1100)]
        try require(DictationPanel.displayIndex(for: CGRect(x: 40, y: 950, width: 780, height: 500), screens: screens) == 1 &&
                    DictationPanel.displayIndex(for: CGRect(x: 1100, y: 200, width: 700, height: 400), screens: screens) == 2,
                    "Fn bar did not follow the front window on a stacked or spanning display")
    }

    private static func checkStandaloneMeter(_ controller: DictationController, in root: URL) throws {
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let reader = StandaloneWhisperFlow.observeLevels(in: folder, receive: controller.receiveStandaloneLevel) else {
            throw InteractionTestError.failed("Cannot attach local meter")
        }
        defer { reader.cancel() }
        let pipe = folder.appendingPathComponent(".vaulty-levels")
        let writer = try FileHandle(forWritingTo: pipe)
        defer { try? writer.close(); try? FileManager.default.removeItem(at: pipe) }
        try writer.write(contentsOf: Data([128]))
        try require(wait(1) { controller.barMode == .standalone && controller.level == 0.5 }, "Missed meter-only start")
        controller.refreshStandalone()
        try require(controller.barMode == .standalone, "Stale Core Audio event hid a live hold")
        try writer.write(contentsOf: Data([1]))
        try require(wait(1) { controller.level == 0 && controller.barMode == .standalone }, "Silence ended a hold")
        try writer.write(contentsOf: Data([0]))
        try require(wait(1) { controller.barMode == .hidden }, "Explicit stop did not hide the bar")
        try writer.write(contentsOf: Data([255]))
        try require(wait(1) { controller.level == 1 } && wait(2) { controller.barMode == .hidden && controller.level == 0 },
                    "A disconnected writer left a stale meter")
    }

    private static func preview(controller: DictationController, in root: URL, name: String) throws {
        _ = NSApplication.shared
        let content = ZStack {
            AppBackground()
            DictationControl(controller: controller, library: controller.library)
        }
        .environment(\.vaultyMaterialSnapshot, true)
        .preferredColorScheme(.dark)
        .frame(width: 860, height: 550)
        let view = NSHostingView(rootView: content)
        view.frame = NSRect(x: 0, y: 0, width: 860, height: 550)
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw InteractionTestError.failed("Could not render the speech workspace")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: root.appendingPathComponent(name))
    }

    private static func wait(_ timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
        return condition()
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: "DictationTest", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
}
