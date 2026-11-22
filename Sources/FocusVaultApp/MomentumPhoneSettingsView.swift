import SwiftUI

@MainActor
struct MomentumPhoneSettingsView: View {
    @ObservedObject var phone: MomentumPhoneModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Vaulty on your phone", systemImage: "iphone").font(.system(size: 20, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("phone-done")
            }
            Text("Same chat. Private notifications. Your Mac stays in charge.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Text("1. Connect Tailscale on your Mac and phone.").font(.system(size: 13, weight: .medium))
                Text(phone.privateConnection).font(.system(size: 12)).foregroundStyle(.secondary)
                TextField("https://your-mac.your-tailnet.ts.net", text: $phone.origin)
                    .textFieldStyle(.roundedBorder).disabled(phone.isRunning)
                    .accessibilityLabel("Private phone address").accessibilityIdentifier("phone-origin")
                HStack {
                    Button(phone.isRunning ? "Stop companion" : "Start companion") { if phone.isRunning { phone.stop() } else { phone.start() } }
                        .disabled(phone.isBusy || (phone.isRunning && !phone.ownsServer)).accessibilityIdentifier("phone-start")
                    Button("Refresh") { phone.inspect() }.disabled(phone.isBusy)
                    Spacer()
                    if phone.isBusy { ProgressView().controlSize(.small) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                Text("2. Enable the private HTTPS link.").font(.system(size: 13, weight: .medium))
                Text("Copy and run the command in Terminal. It enables Tailscale Serve—not public Funnel access.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                HStack {
                    Button("Copy private-link command") { phone.copyPrivateLinkCommand() }
                    Button("Open phone link") { phone.openPhone() }.disabled(!phone.canOpenPhone)
                }
            }
            Divider()
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("3. Open the link on your phone and pair.").font(.system(size: 13, weight: .medium))
                    Text("Add Vaulty to your Home Screen. Enable notifications there when you’re ready.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    if let code = phone.pairingCode {
                        Text(code).font(.system(size: 29, weight: .semibold, design: .monospaced)).tracking(3).textSelection(.enabled)
                            .accessibilityIdentifier("phone-pairing-code")
                    }
                }
                Spacer()
                Button("New pairing code") { phone.pair() }.disabled(!phone.isRunning || phone.isBusy)
                    .accessibilityIdentifier("phone-pair")
            }
            Text(phone.message).font(.system(size: 12)).foregroundStyle(Tideglass.seafoam)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("phone-status")
            if !phone.devices.isEmpty {
                VStack(spacing: 9) {
                    ForEach(phone.devices) { device in
                        HStack {
                            Text(device.name).font(.system(size: 12))
                            Text(device.pushEnabled ? "Notifications on" : "Notifications off").font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            Button("Test") { phone.testPush(device) }.disabled(!device.pushEnabled || phone.isBusy)
                            Button("Revoke", role: .destructive) { phone.revoke(device) }.disabled(phone.isBusy)
                        }
                    }
                }
            }
            Text("The Mac must be awake and Vaulty running. Notifications hide message content. Phone-only reminders and activity tracking are not included.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        }
        .frame(width: 600, height: 620).background(AppBackground()).preferredColorScheme(.dark)
        .onAppear { phone.inspect() }
    }
}
