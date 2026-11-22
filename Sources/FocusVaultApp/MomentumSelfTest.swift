import AppKit
import Combine
import Foundation
import SwiftUI
import VaultyCore

@MainActor
enum MomentumSelfTest {
    static func response(id: String = UUID().uuidString, path: String = "next.md", at date: Date = Date()) -> MomentumResponse {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return MomentumResponse(requestId: id, reasoningMode: "source-based",
            action: MomentumAction(title: "Open the outline and write one rough paragraph.",
                reason: "Your note lists this next step. Verify its current status before starting another build.",
                minutes: 15, sourcePath: path, sourceLine: 1),
            sources: [MomentumSource(path: path, line: 1)], observedAt: formatter.string(from: date))
    }

    static func fixtureModel(in directory: URL) throws -> FocusVaultAppModel {
        let hosts = directory.appendingPathComponent("hosts")
        try "127.0.0.1 localhost\n".write(to: hosts, atomically: true, encoding: .utf8)
        _ = try FocusVaultBlocker(hostsFileURL: hosts).block()
        let suite = "VaultyMomentumFixture.\(directory.lastPathComponent)"
        let defaults = UserDefaults(suiteName: suite)!
        // This fixture has no real blocker commands or host-file side effects outside its temporary directory.
        return FocusVaultAppModel(hostsFileURL: hosts,
            privilegedAction: { _, completion in completion(.success("fixture")) },
            guardInstalled: { false }, defaults: defaults, startsStatusTimer: false)
    }

    static func run(in directory: URL) throws {
        defer { UserDefaults.standard.removePersistentDomain(forName: "VaultyMomentumFixture.\(directory.lastPathComponent)") }
        let vault = directory.appendingPathComponent("momentum-vault")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try "# Next action\n".write(to: vault.appendingPathComponent("next.md"), atomically: true, encoding: .utf8)
        let directoryNote = vault.appendingPathComponent("directory.md")
        try FileManager.default.createDirectory(at: directoryNote, withIntermediateDirectories: true)
        try check(response(path: "directory.md").sourceURL(vaultURL: vault) == nil, "Markdown directory accepted as a note")
        let outsideNote = directory.appendingPathComponent("outside.md")
        try "outside".write(to: outsideNote, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: vault.appendingPathComponent("escape.md"), withDestinationURL: outsideNote)
        try check(response(path: "escape.md").sourceURL(vaultURL: vault) == nil, "symlink source escaped vault")
        let value = response()
        _ = try value.validated(expectedRequestID: value.requestId)
        _ = try response(id: value.requestId!.lowercased()).validated(expectedRequestID: value.requestId)
        try check(value.isFresh(), "fresh response rejected")
        try check(!response(at: Date().addingTimeInterval(-1_801)).isFresh(), "stale response accepted")
        try check(!response(at: Date().addingTimeInterval(120)).isFresh(), "future response accepted")
        try check(value.sourceURL(vaultURL: vault) != nil, "approved note missing")
        try check(response(path: "../hosts").sourceURL(vaultURL: vault) == nil, "source traversal accepted")
        try check(response(path: "https://example.com").sourceURL(vaultURL: vault) == nil, "arbitrary URL accepted")
        do {
            _ = try value.validated(expectedRequestID: UUID().uuidString)
            throw InteractionTestError.failed("mismatched request accepted")
        } catch MomentumDecisionError.invalidResponse {}
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
        var action = object["action"] as! [String: Any]
        action["minutes"] = 999
        object["action"] = action
        let invalid = try JSONDecoder().decode(MomentumResponse.self, from: JSONSerialization.data(withJSONObject: object))
        do {
            _ = try invalid.validated()
            throw InteractionTestError.failed("out-of-bounds estimate accepted")
        } catch MomentumDecisionError.invalidResponse {}

        let state = directory.appendingPathComponent("momentum-ui/state.json")
        var completions: [(String, MomentumModel.Completion)] = []
        var cancels = 0
        let model = MomentumModel(stateURL: state, vaultURL: vault, runner: { id, _, completion in
            completions.append((id, completion))
            return { cancels += 1 }
        })
        model.checkIn()
        model.checkIn()
        try check(completions.count == 1 && model.isLoading, "duplicate check-in was launched")
        let abandoned = completions[0]
        model.cancel()
        try check(!model.isLoading && cancels == 1, "cancel did not stop owned operation")
        model.checkIn()
        let current = completions[1]
        abandoned.1(.success(response(id: abandoned.0)))
        current.1(.success(response(id: current.0)))
        try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 2) { !model.isLoading }, "completion not delivered")
        try check(model.response?.requestId == current.0 && model.canStart, "late cancelled result won")
        let restored = MomentumModel(stateURL: state, vaultURL: vault)
        try check(restored.response == model.response, "action did not survive reopen")
        model.togglePaused()
        try check(model.isPaused && !model.canStart, "pause did not disable Start")
        model.checkIn()
        try check(completions.count == 2, "paused model launched check-in")
        try check(MomentumModel(stateURL: state, vaultURL: vault).isPaused, "pause was not durable")
        model.togglePaused()
        let focus = try fixtureModel(in: directory)
        model.start(minutes: 15, in: focus)
        try check(focus.sessionPhase == .active && focus.intention == model.response?.action?.title.prefix(80).description,
            "Momentum Start did not enter existing focus clock")
        model.start(minutes: 15, in: focus)
        try check(model.error != nil && focus.sessionPhase == .active, "active clock was replaced")
        focus.pauseFocusSession()
        try check(focus.sessionPhase == .paused, "focus pause failed")
        focus.endFocusSession()
        try check(focus.isSystemBlocked, "ending Momentum clock unlocked protection")
        model.showFixture(response(at: Date().addingTimeInterval(-1_801)))
        model.start(minutes: 15, in: focus)
        try check(focus.sessionPhase == .ready, "stale action started a clock")

        var selectedModes: [String] = []
        let modeState = directory.appendingPathComponent("momentum-mode/state.json")
        let modeModel = MomentumModel(stateURL: modeState, vaultURL: vault, runner: { id, mode, completion in
            selectedModes.append(mode)
            completion(.success(response(id: id)))
            return {}
        })
        modeModel.selectReasoningMode("model")
        try check(MomentumModel(stateURL: modeState, vaultURL: vault).reasoningMode == "model", "reasoning choice did not persist")
        modeModel.checkIn()
        try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 2) { !modeModel.isLoading }, "mode check-in did not finish")
        try check(selectedModes == ["model"] && modeModel.response == nil && modeModel.error != nil, "AI request silently accepted source-based fallback")
        modeModel.selectReasoningMode("unknown")
        try check(modeModel.reasoningMode == "model", "unknown reasoning mode was accepted")

        let staleFocus = try fixtureModel(in: directory)
        _ = try staleFocus.blocker.unblock()
        try check(staleFocus.isSystemBlocked, "stale-blocked fixture did not retain its cached flag")
        var falseStart: Result<Void, Error>?
        staleFocus.startFocusSession(minutes: 10) { falseStart = $0 }
        if case .success? = falseStart { throw InteractionTestError.failed("cached protection falsely reported a protected Start") }
        try check(staleFocus.sessionPhase == .ready && !staleFocus.isSystemBlocked, "stale protection started an unprotected clock")

        try testOwnedProcessGroup(in: directory)
        try testStartingTransition(in: directory, vault: vault)

        let expiring = MomentumModel(stateURL: nil, vaultURL: vault)
        expiring.showFixture(response(at: Date().addingTimeInterval(-1_799.5)))
        try check(expiring.canStart, "near-expiry action was unexpectedly stale")
        var expiryEvents = 0
        let observer = expiring.objectWillChange.sink { expiryEvents += 1 }
        try check(VaultyAppInteractionSelfTest.waitUntil(timeout: 2) { expiryEvents > 0 }, "expiry did not invalidate the visible Start control")
        try check(!expiring.canStart, "expired action remained startable")
        observer.cancel()

        let neverStarted = Process()
        neverStarted.executableURL = URL(fileURLWithPath: "/bin/sleep")
        neverStarted.arguments = ["30"]
        let cancelledTask = MomentumProcessTask(process: neverStarted)
        cancelledTask.cancel()
        do {
            _ = try cancelledTask.run(timeout: 1)
            throw InteractionTestError.failed("cancel-before-launch ran a helper")
        } catch is CancellationError {}
        try check(!neverStarted.isRunning, "cancelled helper is running")
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        let timedTask = MomentumProcessTask(process: sleeper)
        let timeoutStart = Date()
        do {
            _ = try timedTask.run(timeout: 0.15)
            throw InteractionTestError.failed("helper timeout was ignored")
        } catch MomentumBridgeError.timedOut {}
        try check(!sleeper.isRunning && Date().timeIntervalSince(timeoutStart) < 3, "timeout did not drain its owned process")

        let old = DashboardWidgetKind.allCases.filter { $0 != .momentum }.map(\.defaultPlacement)
        let migrated = DashboardPlacementEngine.restore(old)
        try check(old.allSatisfy { migrated.contains($0) }, "Momentum migration displaced a customised old widget")
        try check(migrated.contains { $0.kind == .momentum }, "Momentum did not migrate into canvas")
        try check(!VaultyAppInteractionSelfTest.hasDashboardOverlap(migrated), "Momentum layout overlaps")
        let legacyRows = [0, 5, 9, 14, 18, 23, 27, 32, 36]
        let denseOld = zip(old, legacyRows).map { placement, row in
            DashboardWidgetPlacement(kind: placement.kind, column: 0, row: row, width: 4, height: 4)
        }
        let denseMigrated = DashboardPlacementEngine.restore(denseOld)
        try check(denseOld.allSatisfy { denseMigrated.contains($0) }, "dense legacy migration displaced old widgets")
        try check(denseMigrated.first { $0.kind == .momentum }!.row >= denseOld.map(\.maximumRow).max()!, "dense migration did not use reserved trailing space")
        try check(!VaultyAppInteractionSelfTest.hasDashboardOverlap(denseMigrated), "dense migration overlaps")
        print("PASS: Momentum validation, source boundaries, freshness expiry, cancellation races/timeouts, durable pause/reopen, focus Start and dense/additive widget migration")
    }

    static func render(to path: String) -> Int32 {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("momentum-render-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: directory)
                UserDefaults.standard.removePersistentDomain(forName: "VaultyMomentumFixture.\(directory.lastPathComponent)")
            }
            let focus = try fixtureModel(in: directory)
            let momentum = MomentumModel(stateURL: nil)
            momentum.showFixture(response())
            let view = MomentumWidget().environmentObject(focus).environmentObject(momentum)
                .preferredColorScheme(.dark).environment(\.vaultyMaterialSnapshot, true)
                .frame(width: 341, height: 348)
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(x: 0, y: 0, width: 341, height: 348)
            hosting.layoutSubtreeIfNeeded()
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return 1 }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
            try png.write(to: URL(fileURLWithPath: path), options: .atomic)
            print("Created Momentum diagnostic preview: \(path)")
            return 0
        } catch { fputs("Momentum render failed: \(error)\n", stderr); return 1 }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        try VaultyAppInteractionSelfTest.checkApp(condition, message)
    }
}
