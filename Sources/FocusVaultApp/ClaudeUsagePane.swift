import AppKit
import Combine
import SwiftUI

struct ClaudeUsageReport: Decodable {
    enum Status: String, Decodable {
        case ok, unavailable
        case signInRequired = "sign_in_required"
        case cliMissing = "cli_missing"
    }

    struct Window: Decodable {
        let usedPercent: Double
        let resetLabel: String?

        var isValid: Bool {
            usedPercent.isFinite && (0...100).contains(usedPercent)
                && (resetLabel?.utf8.count ?? 0) <= 100
        }
    }

    let status: Status
    let session: Window?
    let week: Window?
}

@MainActor
final class ClaudeUsageModel: ObservableObject {
    struct Snapshot {
        let session: ClaudeUsageReport.Window
        let week: ClaudeUsageReport.Window
        let updatedAt: Date
    }

    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var issue: ClaudeUsageReport.Status?
    @Published private(set) var isRefreshing = false
    @Published private(set) var signInMessage: String?
    private var activeTask: CapturedProcessTask?

    deinit { activeTask?.cancel() }

    func refresh() {
        guard !isRefreshing else { return }
        signInMessage = nil
        guard let script = Self.helperURL() else {
            issue = .unavailable
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script.path]
        process.standardInput = FileHandle.nullDevice
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/usr/bin:/bin"
        ]
        let task = CapturedProcessTask(process)
        activeTask = task
        isRefreshing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = Self.readReport(task)
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeTask = nil
                self.isRefreshing = false
                self.apply(report)
            }
        }
    }

    private nonisolated static func readReport(_ task: CapturedProcessTask) -> ClaudeUsageReport? {
        guard let output = try? task.run(), output.exitStatus == 0, output.stdout.utf8.count <= 1024 else {
            return nil
        }
        return try? JSONDecoder().decode(ClaudeUsageReport.self, from: Data(output.stdout.utf8))
    }

    private func apply(_ report: ClaudeUsageReport?) {
        switch report?.status {
        case .ok:
            guard let session = report?.session, let week = report?.week, session.isValid, week.isValid else {
                issue = .unavailable
                return
            }
            snapshot = Snapshot(session: session, week: week, updatedAt: Date())
            issue = nil
        case .signInRequired:
            snapshot = nil
            issue = .signInRequired
        case .cliMissing:
            snapshot = nil
            issue = .cliMissing
        case .unavailable, nil:
            issue = .unavailable
        }
    }

    func signIn() {
        // Native CLI login owns its browser, terminal I/O and credential store.
        guard issue == .signInRequired, !isRefreshing, let script = Self.helperURL() else { return }
        let files = FileManager.default
        let command = "#!/bin/sh\nexec /usr/bin/python3 -I '\(script.path.replacingOccurrences(of: "'", with: "'\\''"))' --sign-in\n"
        do {
            let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
            let dir = support.appendingPathComponent("Vaulty/ClaudeSignIn", isDirectory: true)
            try files.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let launcher = dir.appendingPathComponent("Claude Sign In.command")
            try command.write(to: launcher, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
            guard NSWorkspace.shared.open(launcher) else { throw CocoaError(.fileNoSuchFile) }
            signInMessage = "Finish signing in in Terminal, then refresh here."
        } catch {
            signInMessage = "In Terminal, run claude auth login --claudeai, then refresh here."
        }
    }

    private static func helperURL() -> URL? {
        if let resource = Bundle.main.url(forResource: "claude_usage", withExtension: "py", subdirectory: "ResearchAgent") {
            return resource
        }
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        let source = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("ResearchAgent/claude_usage.py")
        return FileManager.default.isReadableFile(atPath: source.path) ? source : nil
    }
}

@MainActor
struct ClaudeUsagePane: View {
    @AppStorage("dashboard-claude-usage-enabled") private var isEnabled = false
    @ObservedObject var model: ClaudeUsageModel
    var startsServices = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("CLAUDE USAGE")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(1.6)
                    .foregroundStyle(Tideglass.coral)
                Spacer()
                if model.isRefreshing {
                    ProgressView().controlSize(.small).accessibilityLabel("Refreshing Claude usage")
                } else if isEnabled {
                    Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain)
                        .help("Refresh Claude usage")
                        .accessibilityLabel("Refresh Claude usage")
                        .accessibilityIdentifier("refresh-claude-usage")
                }
            }
            if let snapshot = model.snapshot {
                meter("5-hour window", window: snapshot.session)
                meter("7-day window · All models", window: snapshot.week)
                Spacer(minLength: 0)
                if model.issue == .unavailable {
                    Text("Couldn’t refresh. Showing the last successful read.")
                        .font(.system(size: 11))
                        .foregroundStyle(Tideglass.muted)
                }
                Text("Claude Code · Updated \(snapshot.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 10))
                    .foregroundStyle(Tideglass.muted)
            } else {
                connectionState
                Spacer(minLength: 0)
            }
        }
        .task {
            if startsServices, isEnabled, model.snapshot == nil, model.issue == nil {
                model.refresh()
            }
        }
    }

    @ViewBuilder
    private var connectionState: some View {
        if model.isRefreshing {
            Text("Reading your Claude Code subscription usage…").font(.system(size: 13))
        } else {
            switch model.issue {
            case .signInRequired:
                Text(model.signInMessage ?? "Sign in to Claude Code with your Claude subscription, then refresh.")
                    .font(.system(size: 13))
                Button("Sign in…") { model.signIn() }
                    .accessibilityIdentifier("sign-in-claude-usage")
            case .cliMissing:
                Text("Claude Code isn’t installed in a supported location.").font(.system(size: 13))
                Link("Claude Code setup", destination: URL(string: "https://code.claude.com/docs/en/setup")!)
            case .unavailable, .ok:
                Text("Claude Code didn’t return subscription limits. Try refreshing, or check /usage in Terminal.")
                    .font(.system(size: 13))
            case nil:
                Text("Use your existing Claude Code sign-in to see your subscription limits.")
                    .font(.system(size: 13))
                Button("Connect") {
                    isEnabled = true
                    model.refresh()
                }
                .accessibilityIdentifier("connect-claude-usage")
            }
        }
    }

    private func meter(_ label: String, window: ClaudeUsageReport.Window) -> some View {
        let remaining = 100 - window.usedPercent
        let percent = remaining.formatted(.number.precision(.fractionLength(0...2)))
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                Spacer()
                Text("\(percent)% left").monospacedDigit()
            }
            .font(.system(size: 13, weight: .semibold))
            ProgressView(value: remaining, total: 100)
                .tint(Tideglass.coral)
                .accessibilityLabel(label)
                .accessibilityValue("\(percent) percent remaining")
            Text(window.resetLabel.map { "Resets \($0)" } ?? "Reset time unavailable")
                .font(.system(size: 11))
                .foregroundStyle(Tideglass.muted)
        }
    }
}
