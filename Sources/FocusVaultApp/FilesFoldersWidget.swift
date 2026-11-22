import SwiftUI

@MainActor
struct FilesFoldersWidget: View {
    @StateObject private var chromePicker = ChromeProfilePicker()

    var body: some View {
        GlassCard(cornerRadius: 20, tint: Tideglass.muted) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Files & Folders")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(Tideglass.ink)

                HStack(spacing: 10) {
                    MemoFilesButton()
                    Button(action: chromePicker.open) {
                        Label(chromePicker.isOpening ? "Opening Chrome…" : "Chrome accounts",
                              systemImage: "person.crop.circle.badge.checkmark")
                    }
                    .buttonStyle(GlassButtonStyle(tint: Tideglass.muted))
                    .disabled(chromePicker.isOpening)
                    .help("Open Chrome’s account and profile picker")
                    .accessibilityLabel("Open Chrome account picker")
                    .accessibilityIdentifier("open-chrome-account-picker")
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .alert("Couldn’t open Chrome accounts", isPresented: Binding(
            get: { chromePicker.errorMessage != nil },
            set: { if !$0 { chromePicker.errorMessage = nil } }
        )) {
            if chromePicker.needsAccessibility {
                Button("Open Accessibility Settings", action: chromePicker.openAccessibilitySettings)
            }
            Button("OK", role: .cancel) { chromePicker.errorMessage = nil }
        } message: {
            Text(chromePicker.errorMessage ?? "Try again.")
        }
    }
}
