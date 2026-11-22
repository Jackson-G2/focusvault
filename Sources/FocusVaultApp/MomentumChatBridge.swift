import AppKit
import Foundation

/// Fixed helper entrypoints only. Personal/chat text travels as JSON stdin, never shell code.
enum MomentumChatBridge {
    typealias ChatCompletion = (Result<MomentumChatResponse, Error>) -> Void
    typealias ObservationCompletion = (Result<MomentumObservation, Error>) -> Void

    static func chat(id: String, mode: String, text: String?, selection: MomentumSelection = .defaultModel, stateDirectory: URL? = nil,
                     completion: @escaping ChatCompletion) throws -> (() -> Void) {
        guard ["status", "history", "chat", "proactive"].contains(mode), UUID(uuidString: id) != nil,
              (text?.utf16.count ?? 0) <= 2_000 else { throw MomentumBridgeError.failed }
        var payload: [String: Any] = ["requestId": id, "mode": mode]
        if let text { payload["text"] = text }
        var arguments = ["--subscription", selection.subscription.rawValue, "--model", selection.rawValue]
        if let stateDirectory { arguments += ["--state-dir", stateDirectory.path] }
        return try launch(script: "chat-agent.mjs", node: true, payload: payload, arguments: arguments, timeout: 270) { result in
            completion(result.flatMap { output in
                do { return .success(try JSONDecoder().decode(MomentumChatResponse.self, from: output).validate(for: id)) }
                catch { return .failure(error) }
            })
        }
    }

    static func observe(payload: [String: Any], stateDirectory: URL? = nil, completion: @escaping ObservationCompletion) throws -> (() -> Void) {
        let arguments = stateDirectory.map { ["--state-dir", $0.path] } ?? []
        return try launch(script: "tool_service.py", node: false, payload: ["mode": "observe", "request": payload], arguments: arguments, timeout: 26) { result in
            completion(result.flatMap { data in
                do {
                    let value = try JSONDecoder().decode(MomentumObservation.self, from: data)
                    guard value.ok, value.isFresh, (value.coverage?.count ?? 0) <= 30,
                          (value.decision?.reason.count ?? 0) <= 1_000 else { throw MomentumBridgeError.failed }
                    return .success(value)
                } catch { return .failure(error) }
            })
        }
    }

    static func account(mode: String, progressURL: URL, nonce: String, stateDirectory: URL? = nil,
                        completion: @escaping (Result<MomentumAccountResponse, Error>) -> Void) throws -> (() -> Void) {
        guard ["connect", "status", "disconnect", "verify"].contains(mode), UUID(uuidString: nonce) != nil else { throw MomentumBridgeError.failed }
        var arguments: [String] = []
        if let stateDirectory { arguments += ["--state-dir", stateDirectory.path] }
        if mode == "connect" { arguments += ["--progress-file", progressURL.path, "--nonce", nonce] }
        return try launch(script: "auth-ui.mjs", node: true, payload: ["mode": mode], arguments: arguments, timeout: 300) { result in
            completion(result.flatMap { data in
                do { return .success(try JSONDecoder().decode(MomentumAccountResponse.self, from: data).validated()) }
                catch { return .failure(error) }
            })
        }
    }

    static func sourceHealth(stateDirectory: URL? = nil, completion: @escaping (Result<MomentumSourceHealth, Error>) -> Void) throws -> (() -> Void) {
        let arguments = stateDirectory.map { ["--state-dir", $0.path] } ?? []
        return try launch(script: "tool_service.py", node: false, payload: ["mode": "diagnostics"], arguments: arguments, timeout: 28) { result in
            completion(result.flatMap { data in
                do { return .success(try JSONDecoder().decode(MomentumSourceHealth.self, from: data).validated()) }
                catch { return .failure(error) }
            })
        }
    }

    private static func launch(script name: String, node: Bool, payload: [String: Any], arguments: [String], timeout: TimeInterval,
                               completion: @escaping (Result<Data, Error>) -> Void) throws -> (() -> Void) {
        let folder = try MomentumBridge.locateScript().deletingLastPathComponent()
        let script = folder.appendingPathComponent(name)
        let launcher = folder.appendingPathComponent("launch_group.py")
        guard FileManager.default.isReadableFile(atPath: script.path), FileManager.default.isReadableFile(atPath: launcher.path) else {
            throw MomentumBridgeError.helperMissing
        }
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        guard bytes.count <= 8_192 else { throw MomentumBridgeError.failed }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vaulty-chat-group-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ready = directory.appendingPathComponent("ready.json"), nonce = UUID().uuidString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        var command = [launcher.path, ready.path, nonce]
        if node {
            let candidates = try MomentumBridge.locateNodeCandidates().map(\.path)
            command += ["--node-candidates", String(data: try JSONEncoder().encode(candidates), encoding: .utf8)!]
        } else { command += ["/usr/bin/python3"] }
        process.arguments = command + [script.path] + arguments
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        environment["OPENAI_API_KEY"] = nil
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["NO_COLOR"] = "1"
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        let input = Pipe()
        process.standardInput = input
        try input.fileHandleForWriting.write(contentsOf: bytes + Data([10]))
        try input.fileHandleForWriting.close()
        let task = MomentumProcessTask(process: process, groupReadyURL: ready, groupNonce: nonce, outputLimit: 512 * 1_024)
        DispatchQueue.global(qos: .utility).async {
            do {
                let output = try task.run(timeout: timeout)
                guard let data = output.stdout.data(using: .utf8), data.count <= 512 * 1_024 else { throw MomentumBridgeError.failed }
                // A typed error envelope can still contain canonical transcript/history.
                guard !data.isEmpty else { throw MomentumBridgeError.failed }
                completion(.success(data))
            } catch { completion(.failure(error)) }
        }
        return { task.cancel() }
    }

    static func openSignIn() throws {
        let directory = MomentumModel.defaultStateURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let command = directory.appendingPathComponent("OpenAI Sign In.command")
        try ("#!/bin/bash\nset -e\nexec " + signInCommand() + "\n").write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        guard NSWorkspace.shared.open(command) else { throw MomentumBridgeError.failed }
    }

    static func signInCommand() throws -> String {
        let folder = try MomentumBridge.locateScript().deletingLastPathComponent()
        let auth = folder.appendingPathComponent("auth.mjs")
        guard FileManager.default.isReadableFile(atPath: auth.path), let node = try MomentumBridge.locateNodeCandidates().first else {
            throw MomentumBridgeError.helperMissing
        }
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return "\(quote(node.path)) \(quote(auth.path)) --login"
    }
}
