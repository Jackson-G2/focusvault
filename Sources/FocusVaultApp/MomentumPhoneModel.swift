import AppKit
import Foundation

@MainActor
final class MomentumPhoneModel: ObservableObject {
    struct Device: Identifiable { let id: String; let name: String; let pushEnabled: Bool }
    @Published var origin: String
    @Published private(set) var isRunning = false
    @Published private(set) var isBusy = false
    @Published private(set) var message = "Pair your phone over a private connection."
    @Published private(set) var privateConnection = "Checking Tailscale…"
    @Published private(set) var pairingCode: String?
    @Published private(set) var devices: [Device] = []
    var onConversationChanged: (() -> Void)?
    private var server: Process?
    private let defaults: UserDefaults
    private let stateDirectory: URL?
    private let port: Int

    init(stateDirectory: URL? = nil, defaults: UserDefaults = .standard, port: Int = 48761) {
        self.stateDirectory = stateDirectory; self.defaults = defaults; self.port = port
        self.origin = defaults.string(forKey: "VaultyPhoneOrigin") ?? ""
    }
    private var output = Data()
    private var generation = UUID()
    private var expectedStop = false
    private var cancelControl: (() -> Void)?
    private var controlGeneration = UUID()
    private var codeExpiry: Timer?
    var ownsServer: Bool { server?.isRunning == true }

    deinit { codeExpiry?.invalidate(); cancelControl?(); if server?.isRunning == true { server?.terminate() } }
    var canOpenPhone: Bool { Self.validOrigin(origin) != nil }
    static func validOrigin(_ raw: String) -> URL? {
        guard let parts = URLComponents(string: raw), parts.scheme == "https", let host = parts.host,
              host.hasSuffix(".ts.net"), parts.port == nil, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty || parts.path == "/" else { return nil }
        return parts.url
    }
    private func folder() throws -> URL {
        let result = try MomentumBridge.locateScript().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Companion")
        guard FileManager.default.isReadableFile(atPath: result.appendingPathComponent("server.mjs").path) else { throw MomentumBridgeError.helperMissing }
        return result
    }
    func restore() { if defaults.bool(forKey: "VaultyPhoneEnabled") { start() } }
    func inspect() { inspectPrivateConnection(); control("status") }
    func start() {
        guard !isRunning, server?.isRunning != true, !isBusy else { return }
        guard let url = Self.validOrigin(origin) else { message = "Set your private Tailscale HTTPS address first."; return }
        do {
            let runtime = try folder()
            guard let node = try MomentumBridge.locateNodeCandidates().first else { throw MomentumBridgeError.runtimeMissing }
            let process = Process(), pipe = Pipe(); let token = UUID(); generation = token
            expectedStop = false; output = Data(); isBusy = true
            process.executableURL = node
            process.arguments = [runtime.appendingPathComponent("server.mjs").path, "--origin", url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")), "--port", String(port)]
            if let stateDirectory { process.arguments! += ["--state-dir", stateDirectory.path, "--agent-state-dir", stateDirectory.appendingPathComponent("Agent").path] }
            process.currentDirectoryURL = runtime
            var environment = ProcessInfo.processInfo.environment; environment["OPENAI_API_KEY"] = nil
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"; environment["NO_COLOR"] = "1"
            process.environment = environment; process.standardOutput = pipe; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil; return }
                Task { @MainActor in self?.consume(data, token: token) }
            }
            process.terminationHandler = { [weak self] _ in
                pipe.fileHandleForReading.readabilityHandler = nil
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.server = nil; self.isRunning = false; self.isBusy = false; self.pairingCode = nil
                    self.message = self.expectedStop ? "Phone companion stopped." : "Phone server stopped. Check the private link and try again."
                }
            }
            server = process; try process.run()
            defaults.set(url.absoluteString, forKey: "VaultyPhoneOrigin")
            defaults.set(true, forKey: "VaultyPhoneEnabled")
            message = "Starting the local phone server…"
        } catch { server = nil; isBusy = false; message = "Phone runtime unavailable. Reinstall the current Vaulty build." }
    }
    func stop(persist: Bool = true) {
        if persist { defaults.set(false, forKey: "VaultyPhoneEnabled") }
        expectedStop = true; controlGeneration = UUID(); codeExpiry?.invalidate(); isBusy = false; isRunning = false; cancelControl?(); cancelControl = nil; pairingCode = nil
        if server?.isRunning == true { server?.terminate() }
        else { isRunning = false; isBusy = false; message = "Phone companion stopped." }
    }
    func pair() { control("pair") }
    func revoke(_ device: Device) { control("revoke", deviceID: device.id) }
    func testPush(_ device: Device) { control("push-test", deviceID: device.id) }
    func openPhone() { if let url = Self.validOrigin(origin) { NSWorkspace.shared.open(url) } }
    func copyPrivateLinkCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("tailscale serve --bg http://127.0.0.1:48761", forType: .string)
        message = "Private-link command copied. Run it after connecting Tailscale. This does not enable public Funnel access."
    }
    private func consume(_ bytes: Data, token: UUID) {
        guard generation == token, !expectedStop else { return }
        output.append(bytes)
        guard output.count <= 32_768 else { output = Data(); return }
        while let newline = output.firstIndex(of: 10) {
            let line = Data(output[..<newline]); output.removeSubrange(...newline)
            guard let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let event = (value["event"] ?? value["type"]) as? String else { continue }
            switch event {
            case "ready": isRunning = true; isBusy = false; message = "Local server running. Phone access also needs the private HTTPS link."; control("status")
            case "conversation_changed": onConversationChanged?()
            case "devices_changed", "paired": control("status")
            default: break
            }
        }
    }
    private func control(_ action: String, deviceID: String? = nil) {
        guard !isBusy else { return }
        do {
            let runtime = try folder()
            guard let node = try MomentumBridge.locateNodeCandidates().first else { throw MomentumBridgeError.runtimeMissing }
            let process = Process(); process.executableURL = node
            process.arguments = [runtime.appendingPathComponent("control.mjs").path, "--action", action] + (deviceID.map { ["--device-id", $0] } ?? [])
            if let stateDirectory { process.arguments! += ["--state-dir", stateDirectory.path] }
            process.currentDirectoryURL = runtime; process.standardInput = FileHandle.nullDevice
            let task = MomentumProcessTask(process: process, outputLimit: 32 * 1024)
            isBusy = true; cancelControl = { task.cancel() }
            let controlToken = UUID(); controlGeneration = controlToken
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let result = Result { try task.run(timeout: 12) }
                Task { @MainActor in
                    guard let self, self.controlGeneration == controlToken else { return }; self.isBusy = false; self.cancelControl = nil
                    guard case let .success(captured) = result, let data = captured.stdout.data(using: .utf8),
                          let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any], (value["ok"] as? Bool == true || (action == "push-test" && value["accepted"] as? Bool == true)) else {
                        if action != "status" { self.message = "Phone server unavailable. Start it, then try again." }; return
                    }
                    self.isRunning = value["running"] as? Bool ?? self.isRunning
                    if let items = value["devices"] as? [[String: Any]], items.count <= 8 {
                        self.devices = items.compactMap { item in
                            guard let id = item["id"] as? String, id.count <= 100, let name = item["name"] as? String, name.count <= 80 else { return nil }
                            return Device(id: id, name: name, pushEnabled: item["pushEnabled"] as? Bool ?? false)
                        }
                    }
                    if action == "pair", let code = value["code"] as? String, code.count == 8 {
                        self.codeExpiry?.invalidate()
                        self.codeExpiry = Timer.scheduledTimer(withTimeInterval: max(0, min(600, ((value["expiresAt"] as? Double ?? (Date().timeIntervalSince1970 + 300) * 1000) / 1000) - Date().timeIntervalSince1970)), repeats: false) { [weak self] _ in
                            Task { @MainActor in self?.pairingCode = nil }
                        }
                        self.pairingCode = code; self.message = "Enter this one-use code on your private phone link. It expires shortly."
                    } else if action == "revoke" { self.pairingCode = nil; self.message = "Device revoked."; self.control("status") }
                    else if action == "push-test" { self.message = "Push request accepted. Check your phone; this is not a delivery receipt." }
                }
            }
        } catch { if action != "status" { message = "Phone runtime unavailable." }; isBusy = false }
    }
    private func inspectPrivateConnection() {
        guard let path = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { privateConnection = "Install Tailscale on your Mac and phone."; return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process(); process.executableURL = URL(fileURLWithPath: path); process.arguments = ["status", "--json"]
            let result = try? MomentumProcessTask(process: process, outputLimit: 512 * 1024).run(timeout: 6)
            let data = result?.stdout.data(using: .utf8)
            let value = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            Task { @MainActor in
                guard let self else { return }
                let online = value?["BackendState"] as? String == "Running"
                self.privateConnection = online ? "Tailscale connected. HTTPS Serve still needs to be enabled." : "Tailscale is stopped or unavailable. Connect it on both devices."
                if self.origin.isEmpty, let own = value?["Self"] as? [String: Any], let dns = own["DNSName"] as? String {
                    let proposed = "https://" + dns.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    if Self.validOrigin(proposed) != nil { self.origin = proposed }
                }
            }
        }
    }
}
