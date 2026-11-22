import SwiftUI

struct DictationControl: View {
    @ObservedObject var controller: DictationController


    private var isOff: Bool { controller.state == .off || controller.state == .failed && controller.process == nil }
    private var tint: Color {
        switch controller.state {
        case .ready: return Tideglass.seafoam
        case .failed: return .orange
        case .off: return Tideglass.muted
        default: return Tideglass.signal
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform").foregroundStyle(tint)
                Text("Dictation").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                Text(controller.state.rawValue.capitalized)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tint)
                    .accessibilityIdentifier("dictation-status")
            }
            HStack(alignment: .top, spacing: 8) {
                Text(controller.message)
                    .font(.system(size: 11))
                    .foregroundStyle(Tideglass.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Button(isOff ? (controller.state == .failed ? "Retry" : "Start") : "Stop") {
                    if isOff { controller.start() } else { controller.stop() }
                }
                .buttonStyle(GlassButtonStyle(tint: tint))
                .disabled(controller.state == .stopping)
                .accessibilityIdentifier("dictation-toggle")
                .help("Local Qwen dictation. Hold Fn, release to paste; Esc cancels. Stop terminal WhisperFlow before enabling here. Requires microphone and Accessibility access for Vaulty.")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Local dictation")
    }
}
