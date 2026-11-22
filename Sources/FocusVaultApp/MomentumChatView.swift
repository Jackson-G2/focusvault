import SwiftUI

@MainActor
struct MomentumChatView: View {
    @ObservedObject var chat: MomentumChatModel
    @State private var showingCoverage = false
    @State private var showingReceipts = false
    @FocusState private var composerFocused: Bool

    private var activityStatus: String {
        if chat.isPaused { return "Paused" }
        if chat.observationError != nil { return "Activity unavailable" }
        return chat.observation?.isFresh == true ? "Observing locally" : "Not observing"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Tideglass.muted.opacity(0.10))
            if !chat.configured { connectionBanner }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if chat.messages.isEmpty { emptyConversation }
                        ForEach(chat.messages) { message in bubble(message).id(message.id) }
                        if chat.isSending {
                            HStack(spacing: 9) {
                                ProgressView().controlSize(.small)
                                Text("Thinking…").font(.system(size: 12)).foregroundStyle(Tideglass.muted)
                                Button("Cancel") { chat.cancelSend() }.buttonStyle(.plain)
                                    .font(.system(size: 12)).accessibilityIdentifier("momentum-chat-cancel")
                            }
                        }
                        Color.clear.frame(height: 1).id("conversation-bottom")
                    }
                    .padding(.vertical, 24).padding(.horizontal, 24)
                    .frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
                }
                .onChange(of: chat.messages.last?.id) { _ in reader.scrollTo("conversation-bottom", anchor: .bottom) }
                .onChange(of: chat.isSending) { _ in reader.scrollTo("conversation-bottom", anchor: .bottom) }
            }
            composer
        }
        .sheet(isPresented: $showingCoverage) { MomentumToolsPanel(chat: chat) }
        .onAppear { chat.setVisible(true) }
        .onDisappear { chat.setVisible(false) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Momentum").font(.system(size: 18, weight: .semibold))
            Circle().fill((!chat.isPaused && chat.observation?.isFresh == true) ? Tideglass.seafoam : Tideglass.muted)
                .frame(width: 5, height: 5)
            Text(activityStatus).font(.system(size: 11)).foregroundStyle(Tideglass.muted)
                .help(chat.observationSummary)
            Spacer()
            Button { showingCoverage = true } label: { Image(systemName: "waveform.path").frame(width: 28, height: 28) }
                .buttonStyle(.plain).foregroundStyle(Tideglass.muted)
                .help("Sources & rules").accessibilityLabel("Sources & rules")
                .accessibilityIdentifier("momentum-chat-coverage")
            Button { chat.togglePaused() } label: { Image(systemName: chat.isPaused ? "play" : "pause").frame(width: 28, height: 28) }
                .buttonStyle(.plain).foregroundStyle(Tideglass.muted).padding(.leading, 12)
                .help(chat.isPaused ? "Resume observation" : "Pause observation")
                .accessibilityLabel(chat.isPaused ? "Resume agent" : "Pause agent")
                .accessibilityIdentifier("momentum-chat-pause")
        }
        .padding(.horizontal, 26).padding(.vertical, 15)
    }

    private var connectionBanner: some View {
        HStack(spacing: 12) {
            Text(chat.selection.subscription == .codex ? "Connect OpenAI to chat." : "Sign into Claude Code to use your Claude subscription.")
                .font(.system(size: 12)).foregroundStyle(Tideglass.muted)
            Spacer()
            if chat.selection.subscription == .codex {
                Button("Connect") { chat.connectOpenAI() }.buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Tideglass.signal)
                    .accessibilityIdentifier("momentum-chat-connect")
            } else {
                Button("Copy sign-in command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("claude auth login --claudeai", forType: .string)
                }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Tideglass.signal)
                    .help("Paste in Terminal, sign in, then refresh Momentum.")
                    .accessibilityIdentifier("momentum-chat-connect-claude")
            }
            Button { chat.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).foregroundStyle(Tideglass.muted)
                .help("Refresh connection").accessibilityLabel("Refresh connection")
                .disabled(chat.isRefreshing || chat.isSending || chat.account.isBusy)
                .accessibilityIdentifier("momentum-chat-refresh")
        }
        .padding(.horizontal, 26).padding(.vertical, 11)
        .background(Tideglass.signal.opacity(0.045))
    }

    private var emptyConversation: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("What’s the next move?").font(.system(size: 26, weight: .semibold))
            Text("Tell me what’s stuck. We’ll deal with it.")
                .font(.system(size: 14)).foregroundStyle(Tideglass.muted)
        }
        .padding(.vertical, 34)
    }

    private func bubble(_ message: MomentumChatMessage) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if message.role == "user" { Spacer(minLength: 64) }
            if message.role == "notice" {
                Label(message.text, systemImage: "info.circle")
                    .font(.system(size: 12)).foregroundStyle(Tideglass.muted).textSelection(.enabled)
            } else if message.role == "user" {
                Text(message.text).font(.system(size: 14)).textSelection(.enabled).lineSpacing(4)
                    .padding(.horizontal, 15).padding(.vertical, 11)
                    .background(Tideglass.seafoam.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
            } else {
                Text(message.text).font(.system(size: 15)).textSelection(.enabled).lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if message.role != "user" { Spacer(minLength: 30) }
        }
        .frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = chat.error {
                HStack(alignment: .top, spacing: 12) {
                    Text(error).font(.system(size: 12)).foregroundStyle(Tideglass.signal)
                    Spacer()
                    if chat.canRetry {
                        Button("Retry") { chat.retry() }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
                            .accessibilityIdentifier("momentum-chat-retry")
                    }
                }
            }
            if !chat.receipts.isEmpty {
                DisclosureGroup(isExpanded: $showingReceipts) {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(Array(chat.receipts.enumerated()), id: \.offset) { _, receipt in
                                HStack {
                                    Text(receipt.name.replacingOccurrences(of: "_", with: " "))
                                    Spacer()
                                    Text(receipt.status.replacingOccurrences(of: "_", with: " ")).foregroundStyle(Tideglass.muted)
                                }.font(.system(size: 11))
                            }
                        }
                    }.frame(maxHeight: 120)
                } label: { Text("Sources · \(chat.receipts.count)").font(.system(size: 11)).foregroundStyle(Tideglass.muted) }
                .accessibilityIdentifier("momentum-chat-receipts")
            }
            HStack(alignment: .bottom, spacing: 12) {
                ZStack(alignment: .topLeading) {
                    if chat.draft.isEmpty {
                        Text("Message Momentum…").font(.system(size: 14)).foregroundStyle(Tideglass.muted.opacity(0.7))
                            .padding(.horizontal, 5).padding(.top, 8).allowsHitTesting(false)
                    }
                    TextEditor(text: $chat.draft).font(.system(size: 14)).scrollContentBackground(.hidden)
                        .frame(height: 54).focused($composerFocused)
                        .accessibilityLabel("Message Momentum").accessibilityIdentifier("momentum-chat-input")
                }
                VStack(spacing: 6) {
                    Button { chat.send() } label: { Image(systemName: "arrow.up").font(.system(size: 15, weight: .semibold)) }
                        .buttonStyle(GlassButtonStyle(tint: Tideglass.signal, isProminent: true)).disabled(!chat.canSend)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityLabel("Send message").accessibilityIdentifier("momentum-chat-send")
                    Text("⌘ ↵").font(.system(size: 9)).foregroundStyle(Tideglass.muted)
                }
            }
            .padding(10).background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
            if chat.draft.utf16.count > 2_000 {
                Text("Keep it under 2,000 characters.").font(.system(size: 11)).foregroundStyle(Tideglass.signal)
            }
        }
        .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 18)
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
    }
}
