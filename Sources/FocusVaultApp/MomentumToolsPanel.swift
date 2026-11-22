import SwiftUI

@MainActor
struct MomentumToolsPanel: View {
    @ObservedObject var chat: MomentumChatModel
    @Environment(\.dismiss) private var dismiss
    @State private var intention = ""
    @State private var minutes = "45"
    @State private var youtube = false
    @State private var noCall = false
    @State private var ruleError: String?
    @State private var selected = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Momentum sources & rules").font(.system(size: 20, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("momentum-tools-done")
            }
            Picker("Settings", selection: $selected) {
                Text("Sources").tag(0)
                Text("Personal focus").tag(1)
            }.pickerStyle(.segmented).accessibilityIdentifier("momentum-tools-section")
            if selected == 0 { sources } else { rule }
        }
        .padding(24).frame(width: 640, height: 530)
        .onAppear { if chat.sourceHealth == nil { chat.refreshSources() } }
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("The same checked data is used by the agent.").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                if chat.isCheckingSources { ProgressView().controlSize(.small) }
                Button("Refresh sources") { chat.refreshSources() }.disabled(chat.isCheckingSources)
                    .accessibilityIdentifier("momentum-sources-refresh")
            }
            if let error = chat.sourceError { Text(error).font(.system(size: 12)).foregroundStyle(Tideglass.signal) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let health = chat.sourceHealth {
                        ForEach(health.tools) { tool in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(tool.title).font(.system(size: 13, weight: .semibold))
                                    Spacer()
                                    Text(tool.label).font(.system(size: 11)).foregroundStyle(tool.status == "unavailable" ? Tideglass.signal : Tideglass.muted)
                                }
                                Text(tool.summary).font(.system(size: 12)).textSelection(.enabled)
                                DisclosureGroup("Source details") {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(tool.source)
                                        Text("Read at " + tool.observedAt)
                                        ForEach(tool.warnings, id: \.self) { Text($0) }
                                        if let recovery = tool.recovery { Text(recovery).foregroundStyle(Tideglass.signal) }
                                    }.font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                }.font(.system(size: 11)).foregroundStyle(.secondary)
                            }.padding(12).background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                        }
                    } else {
                        Text(chat.isCheckingSources ? "Reading real sources…" : "No source check yet. Refresh to test each tool.")
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Automation settings") { chat.openAutomationSettings() }.accessibilityIdentifier("momentum-source-permissions")
                Spacer()
                Text("Unknown is not free time. No source writes or automatic blocking.").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }

    private var rule: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let value = chat.personalRule, value.active {
                Text("Personal focus is enabled until \(value.until.formatted(date: .omitted, time: .shortened)).").font(.system(size: 14, weight: .semibold))
                Text(value.intention).font(.system(size: 14))
                Text(value.callFreeUntil != nil ? "No-call availability was supplied by you, not detected from the Mac." : "Calls are still unknown unless a reliable signal is available.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Button("End personal focus") { chat.endPersonalRule() }.accessibilityIdentifier("momentum-rule-end")
            } else {
                Text("Only interrupt during a focus period you choose.").font(.system(size: 14, weight: .semibold))
                TextField("What are you working on?", text: $intention).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("momentum-rule-intention")
                HStack { Text("Minutes"); TextField("45", text: $minutes).frame(width: 70).textFieldStyle(.roundedBorder); Text("1–240").foregroundStyle(.secondary) }.font(.system(size: 12))
                Toggle("YouTube would be a distraction, not research, during this period", isOn: $youtube)
                    .accessibilityIdentifier("momentum-rule-youtube")
                Toggle("I’m not on a call and don’t expect one during this period", isOn: $noCall)
                    .accessibilityIdentifier("momentum-rule-no-call")
                Text("The no-call declaration is optional. Without it, unknown calls keep the agent quiet.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                if let ruleError { Text(ruleError).font(.system(size: 12)).foregroundStyle(Tideglass.signal) }
                Button("Enable personal focus") {
                    guard let count = Int(minutes), chat.beginPersonalRule(intention: intention, minutes: count, youtubeIsDistraction: youtube, noCall: noCall) else {
                        ruleError = "Enter a goal under 100 characters, 1–240 minutes, and confirm the distraction rule."
                        return
                    }
                    ruleError = nil
                }.disabled(!youtube || intention.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("momentum-rule-enable")
            }
            Divider()
            Text("This does not start a blocking timer or change protection. Working hours, calendar events, a known active call, lock/away state, missing permissions and cooldowns still override this rule. It expires automatically.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
