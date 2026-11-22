import Foundation

@MainActor
enum DictationSelfTest {
    static func run(directory: String) -> Int32 {
        do {
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let suite = "Vaulty.DictationTest.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let fixture = root.appendingPathComponent("dictation-fixture.py")
            try Data("""
            import json, signal, sys, time
            if sys.argv[1] == 'ignore': signal.signal(signal.SIGTERM, signal.SIG_IGN)
            print(json.dumps({'state':'ready','message':'Fixture ready'}), flush=True)
            if sys.argv[1] == 'crash': sys.exit(1)
            while True:
                time.sleep(0.2)
                if sys.argv[1] != 'silent':
                    print(json.dumps({'state':'ready','message':'Fixture ready','heartbeat':True}), flush=True)
            """.utf8).write(to: fixture)
            func controller(_ mode: String = "normal") -> DictationController {
                DictationController(defaults: defaults, makeProcess: {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    process.arguments = [fixture.path, mode]
                    return process
                })
            }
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
            print("PASS dictation: off is idle; ready status; duplicate suppression; verified stop/restart; owned-child escalation; bounded crash recovery")
            return 0
        } catch {
            fputs("FAIL dictation: \(error.localizedDescription)\n", stderr)
            return 1
        }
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
