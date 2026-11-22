import SwiftUI

@MainActor
struct MomentumWidget: View {
    @EnvironmentObject private var momentum: MomentumModel
    @EnvironmentObject private var model: FocusVaultAppModel
    @State private var minutes = "15"

    var body: some View {
        GlassCard(cornerRadius: 26, tint: Tideglass.seafoam) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Momentum")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(Tideglass.ink)
                    Spacer()
                    Menu {
                        Button("Source-based — no model") { momentum.selectReasoningMode("source-based") }
                        Button("AI — sends selected context to OpenAI") { momentum.selectReasoningMode("model") }
                    } label: {
                        Text(modeLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Tideglass.muted)
                    }
                    .menuStyle(.borderlessButton)
                    .disabled(momentum.isStarting)
                    .fixedSize()
                    .help("Choose the next check-in mode. The badge shows the current action’s origin. AI requires Momentum’s separate OpenAI subscription sign-in; no provider fallback.")
                    .accessibilityIdentifier("momentum-reasoning")
                }

                if momentum.isPaused {
                    Text("Check-ins paused.")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(Tideglass.ink)
                } else if let action = momentum.response?.action {
                    Text(action.title)
                        .font(.system(size: 19, weight: .semibold, design: .rounded))
                        .foregroundStyle(Tideglass.ink)
                        .lineLimit(3)
                        .accessibilityIdentifier("momentum-next-action")
                    Text(action.reason)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Tideglass.muted)
                        .lineLimit(3)
                    if !momentum.isFresh {
                        Text("Check in again before starting.")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Tideglass.coral)
                    }
                } else {
                    Text("One useful next step.")
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .foregroundStyle(Tideglass.ink)
                    Text("Reads your Life Doc and Hermes history when you check in. No automatic nudges.")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Tideglass.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = momentum.error {
                    Text(error)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Tideglass.coral)
                        .lineLimit(3)
                        .accessibilityIdentifier("momentum-error")
                } else if let notice = momentum.notice {
                    Text(notice)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Tideglass.seafoam)
                }

                Spacer(minLength: 0)
                controls
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onChange(of: momentum.response?.requestId) { _ in
            minutes = String(momentum.response?.action?.minutes ?? 15)
        }
        .onAppear { minutes = String(momentum.response?.action?.minutes ?? 15) }
    }

    private var modeLabel: String {
        if momentum.isLoading { return "Checking…" }
        if momentum.isPaused { return "Paused" }
        if momentum.response?.reasoningMode == "model" { return "AI" }
        if momentum.response == nil { return momentum.reasoningMode == "model" ? "AI selected" : "On demand" }
        return "Source-based"
    }

    private var selectedMinutes: Int? {
        guard let value = Int(minutes), (1...240).contains(value) else { return nil }
        return value
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if momentum.response?.action != nil, !momentum.isPaused {
                HStack(spacing: 8) {
                    Button(momentum.isStarting ? "Starting…" : "Start") {
                        if let selectedMinutes { momentum.start(minutes: selectedMinutes, in: model) }
                    }
                    .buttonStyle(GlassButtonStyle(tint: Tideglass.signal, isProminent: true))
                    .disabled(!momentum.canStart || model.isBusy || model.sessionPhase == .active || model.sessionPhase == .paused || selectedMinutes == nil)
                    .help("Start the existing task clock. Starting will block YouTube if it is open.")
                    .accessibilityIdentifier("momentum-start")
                    TextField("15", text: $minutes)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 48)
                        .accessibilityLabel("Momentum task estimate in minutes")
                        .accessibilityIdentifier("momentum-minutes")
                        .onChange(of: minutes) { value in
                            let cleaned = String(value.filter { $0.isNumber }.prefix(3))
                            if cleaned != value { minutes = cleaned }
                        }
                    Text("min")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Tideglass.muted)
                    Spacer(minLength: 0)
                    Button { momentum.revealSource() } label: { Image(systemName: "doc.text") }
                        .buttonStyle(GlassButtonStyle(tint: Tideglass.muted))
                        .disabled(momentum.sourceURL == nil)
                        .help("Reveal the source note in Finder")
                        .accessibilityLabel("Show Momentum source note")
                        .accessibilityIdentifier("momentum-source")
                }
                Text(selectedMinutes == nil ? "Enter 1–240 minutes." : (model.isSystemBlocked ? "Uses your existing focus clock." : "Starting will block YouTube."))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(selectedMinutes == nil ? Tideglass.coral : Tideglass.muted)
            }
            HStack(spacing: 8) {
                if momentum.isLoading {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { momentum.cancel() }
                        .buttonStyle(GlassButtonStyle(tint: Tideglass.muted))
                        .accessibilityIdentifier("momentum-cancel")
                } else if !momentum.isPaused {
                    Button(momentum.response == nil ? "Check in" : "Check in again") { momentum.checkIn() }
                        .buttonStyle(GlassButtonStyle(tint: momentum.response == nil ? Tideglass.signal : Tideglass.muted,
                            isProminent: momentum.response == nil))
                        .disabled(momentum.isStarting)
                        .accessibilityIdentifier("momentum-checkin")
                }
                Spacer(minLength: 0)
                Button(momentum.isPaused ? "Resume" : "Pause") { momentum.togglePaused() }
                    .buttonStyle(GlassButtonStyle(tint: Tideglass.muted))
                    .disabled(momentum.isStarting)
                    .accessibilityIdentifier("momentum-pause")
            }
        }
    }
}
