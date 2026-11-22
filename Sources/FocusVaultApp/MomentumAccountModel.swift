import AppKit
import Foundation
import SwiftUI

struct MomentumAccountResponse: Decodable {
    let ok: Bool
    let configured: Bool
    let model: String
    let thinking: String
    let verified: Bool?
    let errorCode: String?
    let error: String?

    func validated() throws -> Self {
        guard model == MomentumSelection.defaultModel.rawValue, thinking == MomentumSelection.defaultEffort, (error?.count ?? 0) <= 2_000,
              (errorCode?.count ?? 0) <= 100 else { throw MomentumBridgeError.failed }
        return self
    }
}

@MainActor
final class MomentumAccountModel: ObservableObject {
    @Published private(set) var configured = false
    @Published private(set) var verified = false
    @Published private(set) var isBusy = false
    @Published private(set) var message = "Connect your OpenAI ChatGPT account."
    @Published private(set) var error: String?
    var onConnectionChanged: (() -> Void)?
    var onWillConnect: (() -> Void)?
    private var cancelOperation: (() -> Void)?
    private var generation = UUID()
    private var progressTimer: Timer?
    private var directory: URL?
    private var openedURL = false
    private let openURL: (URL) -> Bool
    private let stateDirectory: URL?

    init(stateDirectory: URL? = nil, openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.stateDirectory = stateDirectory; self.openURL = openURL
    }
    deinit { progressTimer?.invalidate(); cancelOperation?(); if let directory { try? FileManager.default.removeItem(at: directory) } }

    func refresh() { execute("status") }
    func connect() { onWillConnect?(); execute("connect") }
    func verify() { execute("verify") }
    func disconnect() { onWillConnect?(); execute("disconnect") }

    func cancel() {
        generation = UUID(); cancelOperation?(); cancelOperation = nil
        cleanup(); isBusy = false; message = "Connection cancelled. Your saved account was not removed."
    }

    static func authorizationURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 8_192, let url = URL(string: raw), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "auth.openai.com", parts.port == nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.path == "/api/accounts/authorize",
              parts.queryItems?.contains(where: { $0.name == "redirect_uri" && $0.value == "http://127.0.0.1:1455/auth/callback" }) == true else { return nil }
        return url
    }

    private func execute(_ mode: String) {
        guard !isBusy else { return }
        isBusy = true; error = nil; openedURL = false
        let nonce = UUID().uuidString; generation = UUID(); let token = generation
        message = mode == "verify" ? "Testing \(MomentumSelection.defaultModel.title)…" : mode == "connect" ? "Starting secure OpenAI sign-in…" : "Checking account…"
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vaulty-openai-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directory = folder
            let progress = folder.appendingPathComponent("progress.json")
            cancelOperation = try MomentumChatBridge.account(mode: mode, progressURL: progress, nonce: nonce, stateDirectory: stateDirectory) { [weak self] result in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.cancelOperation = nil; self.isBusy = false; self.cleanup()
                    switch result {
                    case let .success(value):
                        self.configured = value.configured
                        self.verified = value.verified == true
                        self.error = value.error
                        self.message = value.ok ? (value.verified == true ? "\(MomentumSelection.defaultModel.title) verified." : value.configured ? "OpenAI sign-in saved. Test the connection to verify model access." : "No OpenAI account connected.") : "OpenAI connection needs attention."
                        self.onConnectionChanged?()
                    case .failure:
                        self.error = "The account helper could not finish. Retry sign-in or cancel another login using localhost port 1455."
                        self.message = "OpenAI connection unavailable."
                    }
                }
            }
            if mode == "connect" {
                let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.readProgress(progress, nonce: nonce, token: token) }
                }
                RunLoop.main.add(timer, forMode: .common); progressTimer = timer
            }
        } catch {
            isBusy = false; cleanup(); self.error = "The bundled OpenAI account helper is unavailable."
        }
    }

    private func readProgress(_ path: URL, nonce: String, token: UUID) {
        guard generation == token, isBusy, let data = try? Data(contentsOf: path), data.count <= 16_384,
              let progress = try? JSONSerialization.jsonObject(with: data) as? [String: Any], progress["nonce"] as? String == nonce else { return }
        switch progress["status"] as? String {
        case "waiting_browser":
            message = "Finish OpenAI sign-in in your browser. Vaulty will reconnect automatically."
            if !openedURL, let raw = progress["authorizationURL"] as? String {
                guard let url = Self.authorizationURL(raw) else { error = "OpenAI returned an unexpected sign-in address."; cancel(); return }
                openedURL = true
                if !openURL(url) { error = "The sign-in browser could not open. Cancel and try again." }
            }
        case "exchanging": message = "Completing OpenAI sign-in…"
        case "error": error = (progress["error"] as? String).map { String($0.prefix(2_000)) }
        default: break
        }
    }

    private func cleanup() {
        progressTimer?.invalidate(); progressTimer = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }; directory = nil
    }
}
