import SwiftUI

@MainActor
struct VaultyWorkspaceView: View {
    @EnvironmentObject private var model: FocusVaultAppModel
    @EnvironmentObject private var tracker: ProductivityTracker
    @EnvironmentObject private var toolsManager: LocalToolsManager
    @EnvironmentObject private var chat: MomentumChatModel
    @State private var destination = "dashboard"
    @State private var showingAccount = false
    private let startsServices: Bool

    init(startsServices: Bool = true) { self.startsServices = startsServices }

    var body: some View {
        ZStack {
            AppBackground()
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Vaulty").font(.system(size: 18, weight: .semibold)).padding(.trailing, 14)
                    Button { destination = "dashboard" } label: { Label("Dashboard", systemImage: "square.grid.2x2") }
                        .buttonStyle(GlassButtonStyle(tint: destination == "dashboard" ? Tideglass.seafoam : Tideglass.muted))
                        .accessibilityIdentifier("dashboard-tab")
                    Button { destination = "momentum" } label: {
                        HStack(spacing: 7) {
                            Label("Momentum", systemImage: "bubble.left.and.bubble.right")
                            if chat.unreadCount > 0 { Text(String(chat.unreadCount)).font(.system(size: 11, weight: .bold)) }
                        }
                    }
                    .buttonStyle(GlassButtonStyle(tint: destination == "momentum" ? Tideglass.seafoam : Tideglass.muted))
                    .accessibilityIdentifier("open-momentum")
                    Button { destination = "speech" } label: { Label("Speech to Text", systemImage: "waveform") }
                        .buttonStyle(GlassButtonStyle(tint: destination == "speech" ? Tideglass.seafoam : Tideglass.muted))
                        .accessibilityIdentifier("speech-tab")
                    Spacer()
                    if destination == "momentum" {
                        Picker("Subscription", selection: Binding(get: { chat.selection.subscription }, set: chat.selectSubscription)) {
                            ForEach(MomentumSubscription.allCases) { subscription in Text(subscription.title).tag(subscription) }
                        }
                        .labelsHidden().fixedSize().accessibilityLabel("Momentum subscription")
                        .accessibilityIdentifier("momentum-subscription-selector")
                        .help("The selected subscription receives Momentum chat and any sources used in the reply.")
                        .disabled(!chat.canSelectModel)
                        Picker("Model", selection: Binding(get: { chat.selection }, set: chat.selectModel)) {
                            ForEach(MomentumSelection.allCases.filter { $0.subscription == chat.selection.subscription }) { model in Text(model.title).tag(model) }
                        }
                        .labelsHidden().fixedSize().accessibilityLabel("Momentum model")
                        .accessibilityIdentifier("momentum-model-selector")
                        .disabled(!chat.canSelectModel)
                    }
                    Button { showingAccount = true } label: { Image(systemName: "gearshape").font(.system(size: 16)) }
                        .buttonStyle(GlassButtonStyle(tint: Tideglass.muted))
                        .help("OpenAI account and phone companion")
                        .keyboardShortcut(",", modifiers: .command)
                        .accessibilityLabel("OpenAI account settings")
                        .accessibilityIdentifier("momentum-account-settings")
                }
                .padding(.horizontal, 26).padding(.vertical, 16)
                Divider().overlay(Tideglass.muted.opacity(0.10))
                if destination == "momentum" {
                    MomentumChatView(chat: chat)
                } else if destination == "speech" {
                    DictationControl(controller: toolsManager.dictation, library: toolsManager.dictation.library)
                } else {
                    FocusVaultDashboard(startsServices: startsServices)
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingAccount) { MomentumAccountSettingsView(account: chat.account, phone: chat.phone) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("VaultyOpenOpenAISettings"))) { _ in showingAccount = true }
        .sheet(
            item: Binding(
                get: { model.unlockChallengeRequest },
                set: { request in
                    if request == nil, model.unlockChallengeRequest != nil {
                        model.cancelUnlockChallenge()
                    }
                }
            )
        ) { _ in
            UnlockChallengeSheet(model: model)
        }

        .task {
            guard startsServices else { return }
            model.refresh()
            tracker.start()
            toolsManager.caffeinate.restoreEnabledState()
            toolsManager.dictation.attachPanel()
            toolsManager.dictation.restoreEnabledState()
            chat.start(focus: model)
            chat.phone.restore()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("VaultyOpenMomentumChat"))) { _ in destination = "momentum" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in chat.stop() }
    }
}
