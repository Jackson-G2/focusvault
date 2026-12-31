import SwiftUI

struct DictationEngineCard: View {
    @ObservedObject var controller: DictationController
    @Binding var settings: Bool
    @State private var confirmSecondWorker = false

    private var standaloneOnly: Bool {
        controller.model.isLocal && controller.standaloneRunning && controller.canConfigure
    }

    private var status: String {
        if controller.model.isLocal && controller.barMode == .standalone { return "Listening" }
        if standaloneOnly && controller.state == .off { return "Standalone running" }
        return controller.state.rawValue.capitalized
    }

    private var tint: Color {
        if controller.model.isLocal && controller.barMode == .standalone { return Tideglass.coral }
        switch controller.state {
        case .recording, .failed: return Tideglass.coral
        case .starting, .stopping, .recovering, .transcribing: return Tideglass.signal
        case .off: return standaloneOnly ? Tideglass.seafoam : Tideglass.muted
        case .ready: return Tideglass.seafoam
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(controller.model.isLocal ? "WhisperFlow" : controller.model.title)
                        .font(.system(size: 26, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    HStack(spacing: 7) {
                        Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(status).foregroundStyle(tint).accessibilityIdentifier("dictation-status")
                        Text(controller.model.isLocal ? "·  On this Mac" : "·  Audio sent to OpenAI")
                            .foregroundStyle(Tideglass.muted)
                        if controller.state == .ready {
                            Text("·  " + controller.message).foregroundStyle(Tideglass.muted)
                        } else if standaloneOnly && controller.state == .off {
                            Text("·  Hold Fn in any app").foregroundStyle(Tideglass.muted)
                        }
                    }
                    .font(.callout.weight(.medium))
                }
                .frame(maxWidth: 285, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                toggle
                Button { settings = true } label: { Label("Dictation settings", systemImage: "slider.horizontal.3") }
                    .labelStyle(.iconOnly).buttonStyle(GlassButtonStyle(tint: Tideglass.ink))
                    .accessibilityIdentifier("dictation-settings").help("Dictation settings")
            }
            .scenicHeader(.river, trailing: 228, height: 108)
            if controller.state == .failed || controller.state == .recovering {
                Text(controller.message).font(.callout).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
            }
        }
        .alert("Start a second copy of the model?", isPresented: $confirmSecondWorker) {
            Button("Enable Vaulty bar") { controller.requestStart() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("WhisperFlow already handles Fn. Vaulty loads its own copy for the floating bar.")
        }
    }

    private var toggle: some View {
        let conflict = controller.canConfigure && controller.standaloneRunning && controller.useFn
        let startTitle = standaloneOnly ? "Enable in Vaulty" : "Enable dictation"
        let title = conflict ? "Enable in Vaulty" : (controller.state == .failed ? "Try again" : startTitle)
        return Button(controller.canConfigure ? title : "Turn off") {
            controller.refreshStandalone()
            if !controller.canConfigure { controller.stop() }
            else if controller.standaloneRunning && controller.useFn { return }
            else if standaloneOnly { confirmSecondWorker = true }
            else { controller.requestStart() }
        }
        .buttonStyle(GlassButtonStyle(tint: Tideglass.seafoam, isProminent: controller.canConfigure && !standaloneOnly))
        .disabled(conflict || controller.state == .stopping)
        .help(conflict ? "Stop standalone WhisperFlow before enabling Fn in Vaulty." : "Vaulty remembers this choice when it opens.")
        .accessibilityIdentifier("dictation-toggle")
    }
}
