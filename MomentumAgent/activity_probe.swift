import AppKit
import CoreGraphics
import Foundation
import Carbon
import IOKit

// Read-only, bounded snapshot. Never request permission or launch a target.
// URLs exist only transiently for host parsing; no titles, content or input capture.
func timestamp() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date())
}
func component(_ status: String, _ source: String, _ reason: String) -> [String: Any] {
    ["status": status, "source": source, "reason": reason, "observedAt": timestamp()]
}
func boolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}
func code(_ text: String) -> UInt32 {
    text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}
func recovery(_ error: Int) -> String {
    switch error {
    case -1743, -1744: return "Automation is not authorized. Review Automation settings for the actual invoking app; this probe never requests access."
    case -600: return "The browser process exited; retry only while it is already running."
    case -1712: return "The running browser did not reply before the timeout; retry later."
    case -1719, -1728: return "The browser rejected an object reference; retry with an existing readable window. This error alone does not establish zero windows."
    case -1708: return "The browser did not handle this read-only Apple Event; its scripting adapter may be unsupported."
    case -1700: return "The browser could not coerce the requested scripting object or result; check adapter compatibility. No window or permission state is inferred."
    default: return "The read-only Apple Event failed; inspect the numeric code and browser scripting support without changing permissions automatically."
    }
}
let browsers = ["com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "com.apple.Safari"]
let requests = CommandLine.arguments.dropFirst()
guard requests.count <= 1, requests.allSatisfy({ $0.hasPrefix("--browser=") }) else { exit(2) }
let requested = requests.first.map { String($0.dropFirst("--browser=".count)) }
if let requested, !browsers.contains(requested) { exit(2) }

let app = NSWorkspace.shared.frontmostApplication
let bundle = app?.bundleIdentifier
var foreground = component(app == nil ? "unknown" : "observed", "NSWorkspace.frontmostApplication", app == nil ? "No foreground application was returned." : "Foreground application identity only; not task or call evidence.")
foreground["bundleId"] = bundle ?? NSNull() as Any
if let name = app?.localizedName { foreground["name"] = String(name.prefix(100)) }
let events: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]
let idle = events.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.filter { $0.isFinite && $0 >= 0 }.min()
var input = component(idle == nil ? "unknown" : "observed", "CGEventSource.secondsSinceLastEventType(combinedSessionState)", "Event age only; no keystrokes or input content. This does not prove user availability.")
input["idleSeconds"] = idle.map { min($0, 31_536_000) } ?? NSNull() as Any

// Public CGSession API documents onConsole/loginDone, but no screen-lock key.
// Read the empirically present IOConsoleLocked property through public IOKit.
// Its schema is OS-dependent: absence/type mismatch is UNKNOWN, never unlocked.
var console = component("unknown", "CGSessionCopyCurrentDictionary + IORegistry root IOConsoleLocked (OS-dependent property)", "No current GUI session dictionary was returned.")
console["locked"] = NSNull()
console["onConsole"] = NSNull()
console["loginDone"] = NSNull()
console["lockStatus"] = "unknown"
if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
    let onConsole = boolean(session[kCGSessionOnConsoleKey as String])
    let loginDone = boolean(session[kCGSessionLoginDoneKey as String])
    console["onConsole"] = onConsole ?? NSNull() as Any
    console["loginDone"] = loginDone ?? NSNull() as Any
    console["sessionStatus"] = onConsole == nil ? "unknown" : "observed"
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    var locked: Bool?
    if root != 0 {
        let value = IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        locked = boolean(value)
        IOObjectRelease(root)
    }
    if onConsole == true, let locked {
        console["locked"] = locked
        console["lockStatus"] = "observed"
        console["status"] = "observed"
        console["reason"] = "Current session is on console; IORegistry explicitly returned the console lock boolean."
    } else {
        console["status"] = "partial"
        console["reason"] = onConsole == true ? "IOConsoleLocked is absent or not a boolean; lock state remains unknown." : "Current session is not confirmed on console; global console lock state cannot be attributed to it."
    }
}

// PID-addressed public Apple Events avoid NSAppleScript's implicit launch behavior
// and target exactly the already-running process, including packaged helper use.
// Codes below match Chrome-family/Safari scripting dictionaries, not UI automation.
func object(_ desired: String, _ form: String, _ selection: NSAppleEventDescriptor, _ container: NSAppleEventDescriptor = .null()) -> NSAppleEventDescriptor {
    let record = NSAppleEventDescriptor.record()
    record.setDescriptor(NSAppleEventDescriptor(typeCode: code(desired)), forKeyword: code("want"))
    record.setDescriptor(container, forKeyword: code("from"))
    record.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: code("form"))
    record.setDescriptor(selection, forKeyword: code("seld"))
    return record.coerce(toDescriptorType: code("obj "))!
}
func readEvent(_ target: NSAppleEventDescriptor, _ eventID: String, _ specifier: NSAppleEventDescriptor) -> (NSAppleEventDescriptor?, Int?) {
    let event = NSAppleEventDescriptor(eventClass: code("core"), eventID: code(eventID), targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    if eventID == "cnte" {
        event.setParam(.null(), forKeyword: keyDirectObject)
        event.setParam(NSAppleEventDescriptor(typeCode: code("cwin")), forKeyword: keyAEObjectClass)
    } else {
        event.setParam(specifier, forKeyword: keyDirectObject)
    }
    do {
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: 2)
        if let error = reply.paramDescriptor(forKeyword: keyErrorNumber), error.int32Value != 0 { return (nil, Int(error.int32Value)) }
        return (reply.paramDescriptor(forKeyword: keyDirectObject), nil)
    } catch let error as NSError { return (nil, error.code) }
}
var browser = component("not_foreground_browser", "PID-addressed read-only browser Apple Events; permission check without prompting", "Foreground application is not an allowlisted browser; no tab was queried.")
browser["domain"] = NSNull()
var capabilities: [[String: Any]] = []
let browserBundle = requested ?? bundle
for candidate in browsers.sorted() {
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: candidate).filter { !$0.isTerminated }
    guard !instances.isEmpty else { continue }
    let selected = instances.first(where: { $0.processIdentifier == app?.processIdentifier }) ?? (instances.count == 1 ? instances[0] : nil)
    guard let running = selected else {
        var capability = component("ambiguous_browser_instance", "NSRunningApplication.runningApplications", "Multiple browser processes share this bundle identifier; no arbitrary instance or tab was selected.")
        capability["bundleId"] = candidate
        capability["instanceCount"] = instances.count
        if candidate == browserBundle {
            browser["bundleId"] = candidate
            browser["matchesForeground"] = false
            browser["status"] = "ambiguous_browser_instance"
            browser["reason"] = "Multiple running instances share this bundle identifier and none is foreground; no tab was queried. Retry when the intended browser is already foreground."
            browser["instanceCount"] = instances.count
            browser["observedAt"] = timestamp()
            capability["contentStatus"] = browser["status"]
        }
        capabilities.append(capability)
        continue
    }
    let target = NSAppleEventDescriptor(processIdentifier: running.processIdentifier)
    let permission = Int(AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false))
    var capability = component(permission == 0 ? "permission_granted_not_content_tested" : "permission_not_granted", "AEDeterminePermissionToAutomateTarget(askUserIfNeeded: false)", permission == 0 ? "Permission check succeeded; this alone does not establish readable browser content." : recovery(permission))
    capability["bundleId"] = candidate
    capability["permissionCode"] = permission
    if candidate == browserBundle {
        browser["bundleId"] = candidate
        browser["matchesForeground"] = candidate == bundle
        browser["permissionCode"] = permission
        if permission != 0 {
            browser["status"] = "permission_not_granted"
            browser["reason"] = recovery(permission)
        } else {
            let (countResult, countError) = readEvent(target, "cnte", .null())
            if let countError {
                browser["status"] = "script_failure"
                browser["errorCode"] = countError
                browser["reason"] = recovery(countError)
            } else if let countResult, countResult.descriptorType == typeSInt32, countResult.int32Value >= 0 {
                let count = countResult.int32Value
                browser["windowCount"] = Int(count)
                if count == 0 {
                    browser["status"] = "no_readable_browser_window"
                    browser["reason"] = "Browser's read-only window count explicitly returned zero. No tab query was sent."
                } else {
                    let frontWindow = object("cwin", "indx", NSAppleEventDescriptor(int32: 1))
                    let tab = object("prop", "prop", NSAppleEventDescriptor(typeCode: code(candidate == "com.apple.Safari" ? "cTab" : "acTa")), frontWindow)
                    let url = object("prop", "prop", NSAppleEventDescriptor(typeCode: code(candidate == "com.apple.Safari" ? "pURL" : "URL ")), tab)
                    let (result, error) = readEvent(target, "getd", url)
                    if let error {
                        browser["status"] = "script_failure"
                        browser["errorCode"] = error
                        browser["reason"] = recovery(error)
                    } else if let raw = result?.stringValue, let parsed = URL(string: raw), let scheme = parsed.scheme?.lowercased() {
                        if ["http", "https"].contains(scheme), let host = parsed.host?.lowercased(), !host.isEmpty, host.count <= 253 {
                            browser["status"] = candidate == bundle ? "observed" : "observed_background_tab_not_attention"
                            browser["domain"] = host
                            browser["reason"] = candidate == bundle ? "Active tab host only; not page content or task evidence." : "Explicitly requested browser's active tab host; background tab is not evidence of attention."
                        } else {
                            browser["status"] = "non_web_page"
                            browser["reason"] = "Active tab did not return an HTTP(S) host; no URL is emitted."
                        }
                    } else {
                        browser["status"] = "unavailable"
                        browser["reason"] = "Browser returned no parseable active-tab URL; no content is emitted."
                    }
                }
            } else {
                browser["status"] = "unavailable"
                browser["reason"] = "Browser did not return a valid window count; zero windows is not assumed."
            }
        }
        browser["observedAt"] = timestamp()
        if permission == 0 {
            capability["status"] = "permission_granted_content_tested"
            capability["source"] = "AEDeterminePermissionToAutomateTarget(false) + PID-addressed read-only Apple Events"
            capability["reason"] = "permissionCode and contentStatus are independent API results; permission alone does not establish tab readability."
        }
        capability["observedAt"] = timestamp()
        capability["contentStatus"] = browser["status"]
        if let error = browser["errorCode"] { capability["errorCode"] = error }
    }
    capabilities.append(capability)
}
if let requested, browser["bundleId"] == nil {
    browser["bundleId"] = requested
    browser["matchesForeground"] = requested == bundle
    browser["status"] = "not_running"
    browser["reason"] = "Requested allowlisted browser is not running; no Apple Event was sent and it was not launched."
}
let output: [String: Any] = [
    "browserCapabilities": capabilities,
    "observedAt": timestamp(), "foreground": foreground, "input": input,
    "browser": browser, "console": console,
    "call": component("unknown", "No reliable call-state adapter connected; CXCallObserver unavailable on macOS", "CXCallObserver is unavailable on macOS. App identity, audio devices and idle time cannot establish absence or presence of a call; no recording or permission request is used."),
    "screenTime": component("not_connected", "No Screen Time database access", "Live observation only; not Apple Screen Time history."),
    "warning": "App/domain/input activity does not prove productivity, distraction, availability or task completion."
]
let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
FileHandle.standardOutput.write(data + Data([10]))
