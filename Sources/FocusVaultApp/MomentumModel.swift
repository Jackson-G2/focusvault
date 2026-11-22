import AppKit
import Combine
import Foundation
import VaultyCore

@MainActor
final class MomentumModel: ObservableObject {
    typealias Completion = (Result<MomentumResponse, Error>) -> Void
    typealias Runner = (String, String, @escaping Completion) throws -> (() -> Void)

    @Published private(set) var response: MomentumResponse?
    @Published private(set) var isLoading = false
    @Published private(set) var isStarting = false
    @Published private(set) var isPaused = false
    @Published private(set) var reasoningMode = "source-based"
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    private let stateURL: URL?
    private let runner: Runner
    private let approvedVaultURL: URL
    private var requestID: String?
    private var cancelRequest: (() -> Void)?
    private var expiryRefresh: DispatchWorkItem?

    nonisolated static var defaultStateURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vaulty/Momentum/ui-state.json")
    }
    nonisolated static var vaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~md~obsidian/Documents/Life-Doc")
    }

    init(stateURL: URL? = MomentumModel.defaultStateURL, vaultURL: URL = MomentumModel.vaultURL, runner: @escaping Runner = MomentumBridge.request) {
        self.stateURL = stateURL
        self.runner = runner
        self.approvedVaultURL = vaultURL
        if let stateURL,
           let attributes = try? FileManager.default.attributesOfItem(atPath: stateURL.path),
           let size = attributes[.size] as? NSNumber, size.intValue <= 64 * 1_024,
           let data = try? Data(contentsOf: stateURL), data.count <= 64 * 1_024,
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            response = try? saved.response?.validated()
            isPaused = saved.paused
            if let mode = saved.reasoningMode, ["source-based", "model"].contains(mode) { reasoningMode = mode }
        }
        scheduleExpiryRefresh()
    }

    deinit { cancelRequest?(); expiryRefresh?.cancel() }

    var isFresh: Bool { response?.isFresh() == true }
    var sourceURL: URL? { response?.sourceURL(vaultURL: approvedVaultURL) }
    var canStart: Bool { !isPaused && !isLoading && !isStarting && isFresh && sourceURL != nil }

    func checkIn() {
        guard !isPaused, !isLoading, !isStarting else { return }
        let id = UUID().uuidString
        requestID = id
        isLoading = true
        error = nil
        notice = nil
        let selectedMode = reasoningMode
        do {
            cancelRequest = try runner(id, selectedMode) { [weak self] result in
                // Always defer: a synchronous fixture must not complete before its cancel handle is stored.
                DispatchQueue.main.async {
                    guard let self, self.requestID == id else { return }
                    self.requestID = nil
                    self.cancelRequest = nil
                    self.isLoading = false
                    do {
                        let value = try result.get().validated(expectedRequestID: id)
                        guard value.isFresh() else { throw MomentumBridgeError.staleDecision }
                        guard value.reasoningMode == selectedMode else { throw MomentumDecisionError.invalidResponse }
                        self.response = value
                        self.scheduleExpiryRefresh()
                        self.persist()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            }
        } catch {
            requestID = nil
            isLoading = false
            self.error = error.localizedDescription
        }
    }

    func cancel() {
        requestID = nil
        let cancellation = cancelRequest
        cancelRequest = nil
        isLoading = false
        cancellation?()
    }

    func selectReasoningMode(_ value: String) {
        guard !isStarting, ["source-based", "model"].contains(value), value != reasoningMode else { return }
        cancel()
        reasoningMode = value
        error = nil
        notice = nil
        persist()
    }

    func togglePaused() {
        guard !isStarting else { return }
        cancel()
        isPaused.toggle()
        notice = nil
        error = nil
        persist()
    }

    func start(minutes: Int, in model: FocusVaultAppModel) {
        guard !isPaused, !isLoading, !isStarting, let response, response.isFresh(), sourceURL != nil,
              let action = response.action, (1...240).contains(minutes) else {
            error = "Check in again before starting this action."
            return
        }
        guard model.sessionPhase != .active && model.sessionPhase != .paused, !model.isBusy else {
            error = "Finish or resume your current focus session first."
            return
        }
        error = nil
        notice = nil
        isStarting = true
        model.startFocusSession(minutes: minutes) { [weak self, weak model] result in
            self?.isStarting = false
            switch result {
            case .success:
                guard let model, model.sessionPhase == .active, (try? model.blocker.isFullyBlocked()) == true else {
                    model?.endFocusSession()
                    self?.error = "Protection could not be verified. The focus clock was not kept running."
                    return
                }
                model.saveIntention(action.title)
                self?.notice = "Focus started."
            case .failure:
                self?.error = model?.lastError ?? "The focus session could not start."
            }
        }
    }

    func revealSource() {
        guard let sourceURL else {
            error = "The source note is unavailable. Check in again."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
    }

    func showFixture(_ value: MomentumResponse) {
        // Used only by isolated self-test/render entrypoints; never enables monitoring.
        response = value
        scheduleExpiryRefresh()
    }

    private func scheduleExpiryRefresh() {
        expiryRefresh?.cancel()
        guard let response, response.isFresh(), let date = response.observedDate else { return }
        let id = response.requestId
        let delay = max(0.1, date.addingTimeInterval(30 * 60).timeIntervalSinceNow + 0.1)
        let refresh = DispatchWorkItem { [weak self] in
            guard self?.response?.requestId == id else { return }
            self?.objectWillChange.send()
        }
        expiryRefresh = refresh
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: refresh)
    }

    private struct Saved: Codable {
        let response: MomentumResponse?
        let paused: Bool
        let reasoningMode: String?
    }

    private func persist() {
        guard let stateURL else { return }
        do {
            let directory = stateURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(Saved(response: response, paused: isPaused, reasoningMode: reasoningMode))
            try data.write(to: stateURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        } catch {
            self.error = "Momentum could not save this state. Your source documents are unchanged."
        }
    }
}
