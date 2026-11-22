import AppKit
import ApplicationServices

/// Opens Chrome's own profile manager, never a Vaulty-managed browser profile.
/// Chrome does not implement a --profile-picker launch switch. Use its native
/// profile menu instead; no profiles/preferences/tabs are selected or edited.
@MainActor
final class ChromeProfilePicker: ObservableObject {
    @Published private(set) var isOpening = false
    @Published var errorMessage: String?
    @Published private(set) var needsAccessibility = false

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func open() {
        guard !isOpening else { return }
        needsAccessibility = false
        errorMessage = nil
        isOpening = true
        Task {
            defer { isOpening = false }
            do { try await showPicker() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func showPicker() async throws {
        guard AXIsProcessTrusted() else {
            needsAccessibility = true
            throw PickerError("Allow Vaulty in System Settings → Privacy & Security → Accessibility, then try again. Chrome’s account picker needs access to its native profile menu.")
        }
        guard let chromeURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            throw PickerError("Google Chrome is not installed.")
        }
        let dataDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        var chrome = Self.runningChrome(in: dataDirectory, applicationURL: chromeURL)
        if chrome == nil {
            try launchChrome(chromeURL, dataDirectory: dataDirectory)
            for _ in 0..<50 {
                try await Task.sleep(nanoseconds: 100_000_000)
                chrome = Self.runningChrome(in: dataDirectory, applicationURL: chromeURL)
                if chrome != nil { break }
            }
        }
        guard let chrome else { throw PickerError("Chrome did not become ready. Open Chrome normally, then try again.") }
        let app = AXUIElementCreateApplication(chrome.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.3)
        chrome.activate(options: [])
        if let picker = Self.pickerWindow(in: app) {
            AXUIElementPerformAction(picker, kAXRaiseAction as CFString)
            return
        }
        // A background-only Chrome has no profile toolbar. Create a window only
        // in that case; leave every existing user window and tab untouched.
        if Self.children(app, attribute: kAXWindowsAttribute).isEmpty {
            try launchChrome(chromeURL, dataDirectory: dataDirectory)
            for _ in 0..<30 {
                try await Task.sleep(nanoseconds: 100_000_000)
                if let picker = Self.pickerWindow(in: app) {
                    AXUIElementPerformAction(picker, kAXRaiseAction as CFString)
                    return
                }
                if !Self.children(app, attribute: kAXWindowsAttribute).isEmpty { break }
            }
        }
        // Shift-Command-M is Chrome's native profile-menu shortcut. Events go
        // to the verified default-data-directory PID, not whichever Chrome
        // instance LaunchServices happens to choose (e.g. an automation profile).
        try await Task.sleep(nanoseconds: 250_000_000)
        if Self.manageButton(in: app) == nil {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 46, keyDown: down) else {
                    throw PickerError("Could not open Chrome’s profile menu.")
                }
                event.flags = [.maskCommand, .maskShift]
                event.postToPid(chrome.processIdentifier)
            }
        }
        var pressed = false
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if let button = Self.manageButton(in: app) {
                guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
                    throw PickerError("Chrome’s Manage profiles button could not be opened.")
                }
                pressed = true
                break
            }
        }
        guard pressed else {
            throw PickerError("Chrome’s profile menu was unavailable. In Chrome, open the profile menu → Manage Chrome profiles, then try again. This shortcut currently supports Chrome’s English interface.")
        }
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if Self.pickerWindow(in: app) != nil { return }
        }
        throw PickerError("Chrome did not show its account picker. Try the profile menu → Manage Chrome profiles in Chrome.")
    }

    private func launchChrome(_ applicationURL: URL, dataDirectory: URL) throws {
        let process = Process()
        process.executableURL = applicationURL.appendingPathComponent("Contents/MacOS/Google Chrome")
        process.arguments = ["--user-data-dir=\(dataDirectory.path)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    static func singletonPID(_ target: String) -> pid_t? {
        guard let separator = target.lastIndex(of: "-") else { return nil }
        let suffix = target[target.index(after: separator)...]
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }),
              let pid = pid_t(suffix), pid > 0 else { return nil }
        return pid
    }

    private static func runningChrome(in dataDirectory: URL, applicationURL: URL) -> NSRunningApplication? {
        guard let lock = try? FileManager.default.destinationOfSymbolicLink(
            atPath: dataDirectory.appendingPathComponent("SingletonLock").path),
              let pid = singletonPID(lock),
              let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "com.google.Chrome",
              app.bundleURL?.resolvingSymlinksInPath() == applicationURL.resolvingSymlinksInPath(),
              !app.isTerminated else { return nil }
        return app
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private static func children(_ element: AXUIElement, attribute: String = kAXChildrenAttribute) -> [AXUIElement] {
        value(element, attribute) as? [AXUIElement] ?? []
    }

    private static func find(_ element: AXUIElement, depth: Int = 0, match: (AXUIElement) -> Bool) -> AXUIElement? {
        guard depth < 12 else { return nil }
        if match(element) { return element }
        // Never inspect or press page content masquerading as a native control.
        if value(element, kAXRoleAttribute) as? String == "AXWebArea" { return nil }
        for child in children(element) {
            if let found = find(child, depth: depth + 1, match: match) { return found }
        }
        return nil
    }

    private static func manageButton(in app: AXUIElement) -> AXUIElement? {
        // Restrict to buttons: profile-named menu items would SWITCH accounts.
        find(app) {
            value($0, kAXRoleAttribute) as? String == kAXButtonRole &&
            value($0, kAXTitleAttribute) as? String == "Manage Chrome profiles"
        }
    }

    private static func pickerWindow(in app: AXUIElement) -> AXUIElement? {
        children(app, attribute: kAXWindowsAttribute).first { window in
            find(window) {
                guard value($0, kAXRoleAttribute) as? String == "AXWebArea" else { return false }
                if let url = value($0, kAXURLAttribute) as? URL,
                   url.scheme == "chrome", url.host == "profile-picker" { return true }
                return value($0, kAXTitleAttribute) as? String == "Who's using Chrome?"
            } != nil
        }
    }

    private struct PickerError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
