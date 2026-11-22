import SwiftUI

@MainActor
struct MomentumAccountSettingsView: View {
    @ObservedObject var account: MomentumAccountModel
    var phone: MomentumPhoneModel? = nil
    @State private var showingPhone = false
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDisconnect = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("OpenAI account", systemImage: "gearshape").font(.system(size: 21, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("openai-account-done")
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack { Text("Codex default").foregroundStyle(.secondary); Spacer(); Text(MomentumSelection.defaultModel.title).fontWeight(.semibold) }
                Text("Change subscription and model from the Momentum tab.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            Divider()
            HStack(alignment: .top, spacing: 10) {
                if account.isBusy { ProgressView().controlSize(.small) }
                else { Image(systemName: account.configured ? "checkmark.circle" : "person.crop.circle.badge.questionmark").foregroundStyle(account.configured ? Tideglass.seafoam : Tideglass.muted) }
                Text(account.message).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if let error = account.error {
                ScrollView { Text(error).font(.system(size: 12)).foregroundStyle(Tideglass.signal).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 90).accessibilityIdentifier("openai-account-error")
            }
            HStack(spacing: 12) {
                if account.isBusy {
                    Button("Cancel") { account.cancel() }.accessibilityIdentifier("openai-account-cancel")
                } else {
                    Button(account.configured ? "Connect / switch account" : "Connect OpenAI") { account.connect() }
                        .buttonStyle(GlassButtonStyle(tint: Tideglass.signal, isProminent: true))
                        .accessibilityIdentifier("openai-account-connect")
                    Button("Test connection") { account.verify() }.disabled(!account.configured)
                        .accessibilityIdentifier("openai-account-verify")
                    Spacer()
                    Button { account.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("Refresh account status")
                    if account.configured {
                        Button("Disconnect", role: .destructive) { confirmingDisconnect = true }
                            .accessibilityIdentifier("openai-account-disconnect")
                    }
                }
            }
            if let phone {
                Button { showingPhone = true } label: { Label("Phone companion…", systemImage: "iphone") }
                    .accessibilityIdentifier("openai-phone-settings")
                    .sheet(isPresented: $showingPhone) { MomentumPhoneSettingsView(phone: phone) }
            }
            Text("Sign in through your browser. Your account stays separate from Hermes. Disconnect keeps your chat history and protection settings.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24).frame(width: 560)
        .background(AppBackground()).preferredColorScheme(.dark)
        .onAppear { account.refresh() }
        .confirmationDialog("Disconnect OpenAI from Vaulty?", isPresented: $confirmingDisconnect) {
            Button("Disconnect", role: .destructive) { account.disconnect() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only Vaulty’s saved sign-in will be removed. Chat history, Hermes and protection settings stay untouched.") }
    }
}
