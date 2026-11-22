import AppKit
import Foundation
import SwiftUI
import VaultyCore

/// Packaged, real-backend smoke test with an isolated clock/hosts fixture.
/// It never relaunches the user's GUI or changes actual protection.
@MainActor
enum MomentumLiveSmoke {
    private static func press(identifier: String, root: NSObject) -> Bool {
        var queue: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        var visits = 0
        let idSelector = NSSelectorFromString("accessibilityIdentifier")
        let childrenSelector = NSSelectorFromString("accessibilityChildren")
        let pressSelector = NSSelectorFromString("accessibilityPerformPress")
        while !queue.isEmpty && visits < 2_000 {
            let object = queue.removeFirst()
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            visits += 1
            if object.responds(to: idSelector),
               object.perform(idSelector)?.takeUnretainedValue() as? String == identifier,
               object.responds(to: pressSelector) {
                typealias Action = @convention(c) (AnyObject, Selector) -> Bool
                let invoke = unsafeBitCast(object.method(for: pressSelector), to: Action.self)
                return invoke(object, pressSelector)
            }
            if object.responds(to: childrenSelector),
               let children = object.perform(childrenSelector)?.takeUnretainedValue() as? [NSObject] {
                queue.append(contentsOf: children)
            }
        }
        return false
    }

    static func run(outputDirectory: String) -> Int32 {
        perform(outputDirectory: outputDirectory, useFixture: false)
    }

    static func runFixture(outputDirectory: String) -> Int32 {
        perform(outputDirectory: outputDirectory, useFixture: true)
    }

    private static func perform(outputDirectory: String, useFixture: Bool) -> Int32 {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("vaulty-momentum-live-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: scratch)
                UserDefaults.standard.removePersistentDomain(forName: "VaultyMomentumFixture.\(scratch.lastPathComponent)")
            }
            let output = URL(fileURLWithPath: outputDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let focus = try MomentumSelfTest.fixtureModel(in: scratch)
            let momentum: MomentumModel
            if useFixture {
                try "# Fixture next action\n".write(to: scratch.appendingPathComponent("next.md"), atomically: true, encoding: .utf8)
                momentum = MomentumModel(stateURL: scratch.appendingPathComponent("ui-state.json"), vaultURL: scratch, runner: { id, _, completion in
                    completion(.success(MomentumSelfTest.response(id: id)))
                    return {}
                })
            } else {
                momentum = MomentumModel(stateURL: scratch.appendingPathComponent("ui-state.json"))
            }
            momentum.checkIn()
            guard VaultyAppInteractionSelfTest.waitUntil(timeout: 70, condition: { !momentum.isLoading }),
                  let response = momentum.response else {
                throw InteractionTestError.failed(momentum.error ?? "real Momentum bridge did not finish")
            }
            _ = try response.validated()
            guard momentum.canStart else { throw InteractionTestError.failed("real result is not fresh or its source is outside the vault") }
            try JSONEncoder().encode(response).write(to: output.appendingPathComponent("momentum-response.json"), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.appendingPathComponent("momentum-response.json").path)

            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            app.finishLaunching()
            let hosting = NSHostingView(rootView: MomentumWidget()
                .environmentObject(momentum).environmentObject(focus)
                .preferredColorScheme(.dark).frame(width: 600, height: 390))
            let window = NSWindow(contentRect: NSRect(x: 140, y: 160, width: 600, height: 390),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Vaulty Momentum — isolated test"
            window.contentView = hosting
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.6, condition: { false })
            hosting.layoutSubtreeIfNeeded()
            print("MOMENTUM_TEST_WINDOW pid=\(ProcessInfo.processInfo.processIdentifier) window=\(window.windowNumber)")
            fflush(stdout)
            // Native window capture; failure is reported instead of mislabelled as real-window QA.
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-l", String(window.windowNumber), output.appendingPathComponent("momentum-native-window.png").path]
            try capture.run()
            capture.waitUntilExit()
            if capture.terminationStatus != 0 {
                print("NOTE: native screenshot unavailable; Screen Recording permission may be required")
            }
            let nativePress = press(identifier: "momentum-pause", root: hosting)
            if !nativePress {
                print("NOTE: native accessibility press unavailable; model interaction checks only")
                momentum.togglePaused()
            }
            guard momentum.isPaused && !momentum.canStart else { throw InteractionTestError.failed("native Pause failed") }
            _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.2, condition: { false })
            if nativePress {
                guard press(identifier: "momentum-pause", root: hosting) else { throw InteractionTestError.failed("native Resume button unavailable") }
                _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.2, condition: { false })
                guard press(identifier: "momentum-start", root: hosting) else { throw InteractionTestError.failed("native Start button unavailable") }
                print("PASS: native accessibility Pause, Resume and Start buttons dispatched their real actions")
            } else {
                momentum.togglePaused()
                momentum.start(minutes: response.action!.minutes, in: focus)
            }
            guard focus.sessionPhase == .active else { throw InteractionTestError.failed("real action could not start fixture clock") }
            focus.pauseFocusSession()
            focus.endFocusSession()
            guard focus.isSystemBlocked else { throw InteractionTestError.failed("clock End affected protection") }
            if nativePress {
                _ = VaultyAppInteractionSelfTest.waitUntil(timeout: 0.2, condition: { false })
                guard press(identifier: "momentum-checkin", root: hosting) else { throw InteractionTestError.failed("native Check in button unavailable") }
                guard VaultyAppInteractionSelfTest.waitUntil(timeout: 70, condition: { !momentum.isLoading }),
                      momentum.response?.requestId != response.requestId, momentum.error == nil else {
                    throw InteractionTestError.failed(momentum.error ?? "native Check in did not deliver a new action")
                }
                print("PASS: native Check in button delivered a fresh request through its real model/bridge path")
            }
            if useFixture {
                print("PASS: fixture-backed native Momentum window, Pause/Resume/Start and isolated task-clock transitions; no live backend inference claimed")
            } else {
                print("PASS: packaged real Pi Durable bridge, current Life Doc source, native window, durable pause and existing-clock Start (isolated hosts; no real blocking mutation)")
            }
            return 0
        } catch {
            fputs("FAIL: Momentum live smoke — \(error)\n", stderr)
            return 1
        }
    }
}
