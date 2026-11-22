import Darwin
import Foundation
import VaultyCore

@MainActor
extension MomentumSelfTest {
    static func testOwnedProcessGroup(in directory: URL) throws {
        let readyDirectory = directory.appendingPathComponent("owned-group")
        try FileManager.default.createDirectory(at: readyDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ready = readyDirectory.appendingPathComponent("ready.json")
        let pidFile = directory.appendingPathComponent("descendant.pid")
        let fixture = directory.appendingPathComponent("descendant-fixture.py")
        let source = """
        import subprocess,sys
        from pathlib import Path
        child=subprocess.Popen([sys.executable,'-c','import signal,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); print("descendant holds stdout",flush=True); time.sleep(30)'])
        Path(sys.argv[1]).write_text(str(child.pid))
        # The leader exits; the child retains the inherited output descriptors.
        """
        try source.write(to: fixture, atomically: true, encoding: .utf8)
        let launcher = try MomentumBridge.locateScript().deletingLastPathComponent().appendingPathComponent("launch_group.py")
        let process = Process()
        let nonce = UUID().uuidString
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [launcher.path, ready.path, nonce, "/usr/bin/python3", fixture.path, pidFile.path]
        let task = MomentumProcessTask(process: process, groupReadyURL: ready, groupNonce: nonce)
        let began = Date()
        do {
            _ = try task.run(timeout: 0.4)
            throw InteractionTestError.failed("descendant-held output escaped timeout")
        } catch MomentumBridgeError.timedOut {}
        try VaultyAppInteractionSelfTest.checkApp(Date().timeIntervalSince(began) < 6, "owned group did not drain in bounded time")
        let childPID = Int32(try String(contentsOf: pidFile).trimmingCharacters(in: .whitespacesAndNewlines))!
        let exited = VaultyAppInteractionSelfTest.waitUntil(timeout: 2) { kill(childPID, 0) != 0 }
        try VaultyAppInteractionSelfTest.checkApp(exited, "cancel left a running descendant")
        try VaultyAppInteractionSelfTest.checkApp(!FileManager.default.fileExists(atPath: readyDirectory.path), "group proof scratch was retained")
        print("PASS: owned backend group terminates a SIGTERM-ignoring descendant holding stdout after its leader exits")
    }

    static func testStartingTransition(in directory: URL, vault: URL) throws {
        let suite = "VaultyMomentumStart.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hosts = directory.appendingPathComponent("async-start-hosts")
        try "127.0.0.1 localhost\n".write(to: hosts, atomically: true, encoding: .utf8)
        var pending: ((Result<YouTubeGuardResponse, Error>) -> Void)?
        var pendingRequest: YouTubeGuardRequest?
        let focus = FocusVaultAppModel(hostsFileURL: hosts, guardRequest: { request, completion in
            pendingRequest = request
            pending = completion
        }, guardInstalled: { true }, defaults: defaults, startsStatusTimer: false)
        var checkIns = 0
        let momentum = MomentumModel(stateURL: nil, vaultURL: vault, runner: { _, _, _ in
            checkIns += 1
            return {}
        })
        let original = response()
        momentum.showFixture(original)
        momentum.start(minutes: 10, in: focus)
        try VaultyAppInteractionSelfTest.checkApp(momentum.isStarting && focus.isBusy, "Start did not reserve its transition")
        momentum.checkIn()
        momentum.togglePaused()
        momentum.selectReasoningMode("model")
        try VaultyAppInteractionSelfTest.checkApp(checkIns == 0 && !momentum.isPaused && momentum.reasoningMode == "source-based", "pending Start allowed action/mode replacement")
        _ = try focus.blocker.block()
        pending?(.success(YouTubeGuardResponse(requestID: pendingRequest!.id, succeeded: true, message: "fixture", completedAt: Date())))
        try VaultyAppInteractionSelfTest.checkApp(!momentum.isStarting && focus.sessionPhase == .active && focus.intention == String(original.action!.title.prefix(80)), "verified Start did not bind its original action")
        focus.endFocusSession()
        print("PASS: asynchronous Start blocks check-in, pause and mode races until fresh protected clock success")
    }
}
