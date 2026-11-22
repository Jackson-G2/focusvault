import Darwin
import Foundation
import VaultyCore

enum MomentumBridgeError: Error, LocalizedError {
    case runtimeMissing, helperMissing, failed, timedOut, staleDecision, modelUnavailable, busy
    var errorDescription: String? {
        switch self {
        case .runtimeMissing: return "Momentum needs Node 26.4 or newer. Install Node, then check in again."
        case .helperMissing: return "The Momentum backend is missing. Use the complete Vaulty build."
        case .failed: return "Momentum could not finish. Your documents and protection are unchanged. Try again."
        case .timedOut: return "The check-in timed out. Try again; your documents are unchanged."
        case .staleDecision: return "That action is out of date. Check in again."
        case .modelUnavailable: return "AI check-in failed. Complete Momentum’s separate OpenAI sign-in, check entitlement, then retry. No fallback was used."
        case .busy: return "Another Momentum check-in or sign-in owns the runtime. Finish that first, then retry."
        }
    }
}

/// Narrow local JSON interface; no shell, arbitrary command, notification or blocker access.
enum MomentumBridge {
    static func request(id: String, reasoningMode: String, completion: @escaping MomentumModel.Completion) throws -> (() -> Void) {
        let script = try locateScript()
        let candidates = try locateNodeCandidates()
        let candidateJSON = String(data: try JSONSerialization.data(withJSONObject: candidates.map(\.path)), encoding: .utf8)!
        let process = Process()
        let launcher = script.deletingLastPathComponent().appendingPathComponent("launch_group.py")
        guard FileManager.default.isReadableFile(atPath: launcher.path) else { throw MomentumBridgeError.helperMissing }
        let groupDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("vaulty-momentum-group-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: groupDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ready = groupDirectory.appendingPathComponent("ready.json")
        let nonce = UUID().uuidString
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [launcher.path, ready.path, nonce, "--node-candidates", candidateJSON, script.path, "--reasoning", reasoningMode, "--model", MomentumSelection.defaultModel.rawValue]
        process.currentDirectoryURL = script.deletingLastPathComponent()
        var environment = ProcessInfo.processInfo.environment
        // This feature uses subscription auth only; never inherit a paid API-key fallback.
        environment["OPENAI_API_KEY"] = nil
        environment["NO_COLOR"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        let pipe = Pipe()
        process.standardInput = pipe
        let payload = try JSONSerialization.data(withJSONObject: ["requestId": id, "mode": "checkin", "limit": 8])
        // Bounded payload fits in the pipe before launch; no model text is used as a command.
        try pipe.fileHandleForWriting.write(contentsOf: payload + Data([10]))
        try pipe.fileHandleForWriting.close()
        let task = MomentumProcessTask(process: process, groupReadyURL: ready, groupNonce: nonce)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let output = try task.run(timeout: 60)
                guard output.stdout.utf8.count <= 64 * 1_024, let bytes = output.stdout.data(using: .utf8) else {
                    throw MomentumDecisionError.invalidResponse
                }
                let result = try JSONDecoder().decode(MomentumResponse.self, from: bytes)
                guard output.exitStatus == 0, result.ok else {
                    if result.error == "Momentum runtime missing" { throw MomentumBridgeError.runtimeMissing }
                    if result.error?.hasPrefix("Momentum is busy") == true { throw MomentumBridgeError.busy }
                    if reasoningMode == "model" { throw MomentumBridgeError.modelUnavailable }
                    throw MomentumBridgeError.failed
                }
                completion(.success(try result.validated(expectedRequestID: id)))
            } catch {
                completion(.failure(error))
            }
        }
        return { task.cancel() }
    }

    static func locateScript() throws -> URL {
        if let bundled = Bundle.main.url(forResource: "agent", withExtension: "mjs", subdirectory: "MomentumAgent") {
            return bundled
        }
        guard Bundle.main.bundleURL.pathExtension != "app" else { throw MomentumBridgeError.helperMissing }
        // Source-relative developer fallback, independent of the GUI launch working directory.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MomentumAgent/agent.mjs")
        guard FileManager.default.isReadableFile(atPath: source.path) else { throw MomentumBridgeError.helperMissing }
        return source
    }

    static func locateNodeCandidates() throws -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            Bundle.main.url(forResource: "node", withExtension: nil, subdirectory: "MomentumRuntime"),
            URL(fileURLWithPath: "/opt/homebrew/bin/node"),
            URL(fileURLWithPath: "/usr/local/bin/node"),
            home.appendingPathComponent(".local/bin/node")
        ].compactMap { $0 }
        let executable = candidates.filter { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard !executable.isEmpty else { throw MomentumBridgeError.runtimeMissing }
        return executable
    }
}

/// One owned request. Launch/cancel serialize; output drains concurrently and stays bounded.
final class MomentumProcessTask: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var cancelled = false
    private var timedOut = false
    private var started = false
    private var claimed = false
    private var finished = false
    private let groupReadyURL: URL?
    private let groupNonce: String?
    private let outputLimit: Int

    init(process: Process, groupReadyURL: URL? = nil, groupNonce: String? = nil, outputLimit: Int = 128 * 1_024) {
        self.process = process
        self.groupReadyURL = groupReadyURL
        self.groupNonce = groupNonce
        self.outputLimit = min(max(outputLimit, 1_024), 1_024 * 1_024)
    }

    func run(timeout: TimeInterval) throws -> CapturedProcessOutput {
        lock.lock()
        guard !claimed else { lock.unlock(); throw CancellationError() }
        claimed = true
        let wasCancelled = cancelled
        lock.unlock()
        defer {
            lock.lock()
            finished = true
            lock.unlock()
            if let groupReadyURL { try? FileManager.default.removeItem(at: groupReadyURL.deletingLastPathComponent()) }
        }
        guard !wasCancelled else { throw CancellationError() }
        let deadline = DispatchWorkItem { [weak self] in self?.cancel(isTimeout: true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        let result = try ProcessOutputCapture.run(process, limit: outputLimit, launch: {
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.cancelled else { throw CancellationError() }
            try self.process.run()
            self.started = true
        })
        lock.lock()
        let expired = timedOut
        let stopped = cancelled
        lock.unlock()
        if expired { throw MomentumBridgeError.timedOut }
        if stopped { throw CancellationError() }
        return result
    }

    /// Private readiness binds this operation to its group even after the leader
    /// exits while descendants still hold our output pipes. Never target the app group.
    private func ownsLiveGroup() -> Bool {
        guard let groupReadyURL, let groupNonce, process.processIdentifier > 1,
              let data = try? Data(contentsOf: groupReadyURL), data.count < 1_024,
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              record["nonce"] as? String == groupNonce,
              (record["pid"] as? NSNumber)?.int32Value == process.processIdentifier else { return false }
        return kill(-process.processIdentifier, 0) == 0
    }

    func cancel() { cancel(isTimeout: false) }

    private func cancel(isTimeout: Bool) {
        lock.lock()
        cancelled = true
        timedOut = timedOut || isTimeout
        if started, !finished {
            if ownsLiveGroup() { kill(-process.processIdentifier, SIGTERM) }
            else if process.isRunning { process.terminate() }
        }
        lock.unlock()
        // A helper that ignores SIGTERM must not keep a cancelled UI operation alive indefinitely.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard started, !finished else { return }
            if ownsLiveGroup() { kill(-process.processIdentifier, SIGKILL) }
            else if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
