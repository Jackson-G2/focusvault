import AppKit
import SwiftUI

/// Receives pointer events without moving the insertion point out of the user's app.
private final class FloatingDictationWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class DictationGearButton: NSButton {
    // NSButton's default accessibility press activates its app, unlike a panel click.
    override func accessibilityPerformPress() -> Bool {
        guard !isHidden, isEnabled else { return false }
        return sendAction(action, to: target)
    }
}

final class DictationPanel: NSObject, NSWindowDelegate {
    private let window: NSPanel
    private let hit: DictationBarButton
    private let hosting: NSHostingView<DictationBarFace>
    private let gear = DictationGearButton()
    private var settings: NSPanel?
    private var hoverTimer: Timer?
    private var screenObserver: NSObjectProtocol?

    init(controller: DictationController) {
        let bounds = NSRect(x: 0, y: 0, width: 132, height: 44)
        window = FloatingDictationWindow(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.canHide = false
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isFloatingPanel = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hosting = NSHostingView(rootView: DictationBarFace(mode: .hidden, meter: controller.$level))
        hit = DictationBarButton(frame: bounds)
        super.init()
        hit.controller = controller
        let content = NSView(frame: bounds)
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        content.addSubview(hosting)
        content.addSubview(hit)
        gear.frame = NSRect(x: 10, y: 7, width: 30, height: 30)
        gear.title = ""
        gear.image = NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "Dictation settings")
        gear.isBordered = false
        gear.contentTintColor = .white
        gear.target = self
        gear.action = #selector(openSettings)
        gear.setAccessibilityElement(true)
        gear.setAccessibilityRole(.button)
        gear.setAccessibilityIdentifier("dictation-bar-settings")
        gear.setAccessibilityLabel("Dictation settings")
        gear.toolTip = "Dictation settings"
        gear.isHidden = true
        content.addSubview(gear)
        content.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                               owner: self, userInfo: nil))
        hit.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Dictation settings") { [weak self] in
            self?.openSettings()
            return true
        }])
        window.contentView = content
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in self?.position() }
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
            workspace.addObserver(self, selector: #selector(recheckDisplay), name: event, object: nil)
        }
    }

    deinit {
        hoverTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        window.orderOut(nil)
    }

    func show(for controller: DictationController) {
        let mode = controller.barMode
        let changed = hosting.rootView.mode != mode
        if changed { hosting.rootView.mode = mode }
        hit.update(mode)
        if mode == .hidden {
            window.orderOut(nil)
        } else if !window.isVisible || (changed && (mode == .recording || mode == .standalone)) {
            position()
            window.orderFrontRegardless()
        }
        // Click-through windows don't get tracking events. Check the cursor only during a
        // passive hold; the idle clickable bar uses AppKit tracking, with no polling.
        let passive = !controller.acceptsBarInput && (mode == .standalone || mode == .recording)
        if passive && hoverTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.updateHover() }
            RunLoop.main.add(timer, forMode: .common)
            hoverTimer = timer
        } else if !passive {
            hoverTimer?.invalidate()
            hoverTimer = nil
        }
        updateHover()
    }

    @objc private func mouseEntered(with event: NSEvent) { updateHover() }
    @objc private func mouseExited(with event: NSEvent) { updateHover() }

    private func updateHover() {
        let point = window.mouseLocationOutsideOfEventStream
        let mode = hosting.rootView.mode
        let hover = mode != .hidden && mode != .transcribing && hit.frame.contains(point)
        if hosting.rootView.hovered != hover {
            gear.isHidden = !hover
            hosting.rootView.hovered = hover
        }
        let ignores = hit.controller?.acceptsBarInput != true && !(hover && gear.frame.contains(point))
        if window.ignoresMouseEvents != ignores { window.ignoresMouseEvents = ignores }
    }

    @objc private func openSettings() {
        guard let controller = hit.controller else { return }
        if let settings { settings.orderFrontRegardless(); return }
        // Opening preferences must not become the target for the pending Fn paste.
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .titled, .closable, .fullSizeContentView],
                            backing: .buffered, defer: true)
        panel.title = "Dictation settings"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.delegate = self
        let view = DictationSettings(controller: controller) { [weak panel] in panel?.close() }
        panel.contentViewController = NSHostingController(rootView: view)
        if let size = panel.contentView?.fittingSize { panel.setContentSize(size) }
        panel.setFrameOrigin(NSPoint(x: round(window.frame.midX - panel.frame.width / 2), y: window.frame.maxY + 4))
        settings = panel
        panel.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) { settings = nil }

    @objc private func recheckDisplay(_ notification: Notification) {
        guard let controller = hit.controller else { return }
        controller.refreshStandalone()
        guard controller.barMode != .hidden else { return }
        position()
        window.orderFrontRegardless()
    }

    private func position() {
        let screens = NSScreen.screens
        let pointer = screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        let followTyping = hit.controller?.barMode == .standalone || hit.controller?.useFn == true
        let active = followTyping && screens.count > 1 ? Self.frontWindowFrame() : nil
        let display = active.flatMap { Self.displayIndex(for: $0, screens: screens.map(\.frame)) }
        let screen = display.map { screens[$0] } ?? pointer ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        window.setFrameOrigin(NSPoint(x: round(frame.midX - window.frame.width / 2), y: frame.minY + 9))
    }

    // Only use window geometry. No AX permission, screenshots or titles required.
    private static func frontWindowFrame() -> CGRect? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        for window in windows {
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), !rect.isEmpty else { continue }
            return rect
        }
        return nil
    }

    static func displayIndex(for quartzWindow: CGRect, screens: [CGRect]) -> Int? {
        guard let primary = screens.first else { return nil }
        var window = quartzWindow
        window.origin.y = primary.maxY - quartzWindow.maxY
        var selected: Int?
        var best: CGFloat = 0
        for (index, screen) in screens.enumerated() {
            let overlap = screen.intersection(window)
            let area = overlap.width * overlap.height
            if area > best { selected = index; best = area }
        }
        return selected
    }
}

final class DictationBarButton: NSView {
    weak var controller: DictationController?
    private var pressedAt: TimeInterval?
    private var latched = false

    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(point) ? self : nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(_ state: DictationBarFace.Mode) {
        if state != .recording && state != .ready {
            latched = false
            pressedAt = nil
        }
        if state == .ready { latched = false }
        setAccessibilityElement(true)
        let interactive = controller?.acceptsBarInput == true
        setAccessibilityRole(interactive ? .button : .staticText)
        setAccessibilityIdentifier("whisperflow-indicator")
        let label: String
        switch state {
        case .standalone: label = "WhisperFlow is listening. Release Fn to finish or press Escape to cancel."
        case .recording: label = "Recording. Escape cancels."
        case .transcribing: label = "Transcribing"
        default: label = controller?.message ?? "Start dictation"
        }
        setAccessibilityLabel(label)
        toolTip = interactive ? "Hold to talk or click for hands-free dictation." : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard controller?.acceptsBarInput == true else { return }
        if latched {
            controller?.send(.finish)
            latched = false
        } else if controller?.barMode == .ready {
            pressedAt = event.timestamp
            controller?.send(.start)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let pressedAt else { return }
        self.pressedAt = nil
        if event.timestamp - pressedAt >= 0.25 {
            controller?.send(.finish)
        } else {
            latched = true
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let controller, controller.acceptsBarInput else { return false }
        if controller.state == .recording {
            controller.send(.finish)
        } else if controller.barMode == .ready {
            controller.send(.start)
        } else { return false }
        return true
    }
}

struct DictationBarFace: View {
    enum Mode { case hidden, ready, standalone, recording, transcribing }
    var mode: Mode
    let meter: Published<Double>.Publisher
    var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var envelope = VoiceEnvelope()

    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                if hovered {
                    Circle().fill(.white.opacity(0.13)).frame(width: 26, height: 26)
                } else if mode == .standalone || mode == .recording {
                    Circle().fill(Tideglass.coral).frame(width: 7, height: 7)
                } else {
                    Image(systemName: mode == .transcribing ? "ellipsis" : "mic.fill")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Tideglass.ink)
                }
            }
            .frame(width: 30, height: 30)
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || mode == .ready || mode == .hidden)) { context in
                let now = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 2) {
                    ForEach(0..<17, id: \.self) { index in
                        let delay = Double(16 - index) / 30
                        let level = reduceMotion ? envelope.target : envelope.value(at: now - delay)
                        Capsule().fill(.white)
                            .frame(width: 2.5, height: Self.height(index, mode: mode, time: reduceMotion ? 0 : now, level: level))
                    }
                }.frame(height: 22)
            }
            .frame(width: 75)
        }
        .padding(.leading, 4).padding(.trailing, 7)
        .frame(width: 120, height: 36)
        .background(Color(white: 0.055), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.16)))
        .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
        .onReceive(meter) { level in
            if mode == .recording || mode == .standalone {
                envelope.update(level, at: Date.timeIntervalSinceReferenceDate)
            }
        }
        .onChange(of: mode) { _ in envelope = VoiceEnvelope() }
        .accessibilityHidden(true)
    }

    static func height(_ index: Int, mode: Mode, time: Double, level: Double) -> CGFloat {
        let x = Double(index - 8)
        let taper = 1 - 0.009 * x * x
        if mode == .ready || mode == .hidden { return 3 + 3 * taper * (1 + cos(x * 1.6)) }
        if mode == .transcribing { return 3 + 4 * (1 + sin(time * 6 - x * 0.55)) }
        // A quiet mic (or a legacy worker without a meter) must never simulate speech.
        return 3 + 19 * min(1, max(0, level - 0.08) * 1.5)
    }
}

/// Rolling microphone history. New peaks enter on the right; interpolate between
/// consecutive samples rather than adding decorative motion to the signal.
struct VoiceEnvelope {
    private var samples: [(time: Double, level: Double)] = []
    var target: Double { samples.last?.level ?? 0 }

    mutating func update(_ level: Double, at time: Double) {
        if let last = samples.last, time < last.time || time - last.time > 0.3 { samples.removeAll() }
        if samples.isEmpty { samples.append((time - 0.05, 0)) }
        samples.append((time, min(1, max(0, level))))
        if samples.count > 24 { samples.removeFirst() }
    }

    func value(at time: Double) -> Double {
        // Delay one audio block to interpolate the leading edge and fade stale input.
        let t = time - 0.05
        guard let i = samples.lastIndex(where: { $0.time <= t }) else { return 0 }
        let a = samples[i]
        if i + 1 == samples.count { return a.level * max(0, 1 - (t - a.time) / 0.15) }
        let b = samples[i + 1]
        return a.level + (b.level - a.level) * (t - a.time) / (b.time - a.time)
    }
}
