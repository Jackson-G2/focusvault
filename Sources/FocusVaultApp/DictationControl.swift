import SwiftUI

struct DictationControl: View {
    @ObservedObject var controller: DictationController
    @ObservedObject var library: DictationLibrary
    @State private var section = "History"
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var settings = false
    @State private var clearing = false
    @State private var spoken = ""
    @State private var replacement = ""
    @State private var copied: UUID?
    @State private var canImport = false
    @State private var importStatus: String?

    private var visibleEntries: [DictationEntry] {
        query.isEmpty ? library.entries : library.entries.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            DictationEngineCard(controller: controller, settings: $settings)
            HStack(spacing: 14) {
                Picker("Dictation library", selection: $section) {
                    Text("History").tag("History")
                    Text("Dictionary").tag("Dictionary")
                }.labelsHidden().pickerStyle(.segmented).fixedSize().tint(Tideglass.elevated)
                .accessibilityIdentifier("dictation-library")
                Spacer()
                if section == "History" && !library.entries.isEmpty {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Tideglass.muted).accessibilityHidden(true)
                        TextField("Search transcripts", text: $query).textFieldStyle(.plain).focused($searching)
                            .accessibilityIdentifier("dictation-search")
                    }
                    .padding(.horizontal, 12).frame(width: 210, height: 30)
                    .background(Tideglass.line, in: Capsule())
                    .overlay(Capsule().strokeBorder(searching ? Tideglass.seafoam : .clear).allowsHitTesting(false))
                    .contentShape(Capsule()).onTapGesture { searching = true }
                    Menu {
                        if canImport { importButton }
                        Button("Clear history…", role: .destructive) { clearing = true }
                    } label: { Image(systemName: "ellipsis.circle").font(.system(size: 17)).frame(width: 28, height: 28) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("History actions").help("History actions")
                    .accessibilityIdentifier("dictation-history-actions")
                }
            }
            .padding(.top, 8)
            if let error = library.error {
                Text(error).font(.callout).foregroundStyle(Tideglass.signal)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if section == "History" {
                        if let importStatus { Text(importStatus).font(.callout).foregroundStyle(Tideglass.muted) }
                        history
                    } else { dictionary }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 20)
        .frame(maxWidth: 1020).frame(maxWidth: .infinity)
        .foregroundStyle(Tideglass.ink)
        .onAppear { refreshWhisperFlow() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshWhisperFlow()
        }
        .sheet(isPresented: $settings) { DictationSettings(controller: controller) }
        .alert("Delete all saved transcripts?", isPresented: $clearing) {
            Button("Delete all", role: .destructive) { library.remove(); query = ""; importStatus = nil }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This clears Vaulty’s history only. Standalone WhisperFlow history is unchanged.") }
    }

    private func refreshWhisperFlow() {
        controller.refreshStandalone()
        canImport = FileManager.default.fileExists(atPath: DictationLibrary.whisperFlowHistory.path)
    }

    private var importButton: some View {
        Button("Import WhisperFlow history") {
            importStatus = library.importHistory().map { added in
                added == 0 ? "History is up to date." : "Imported \(added) transcripts."
            }
        }
        .help("Copy recent standalone transcripts into Vaulty’s history")
        .accessibilityIdentifier("whisperflow-import")
    }

    @ViewBuilder private var history: some View {
        if visibleEntries.isEmpty {
            VStack(spacing: 8) {
                if !library.entries.isEmpty {
                    Text("No matching transcripts.")
                    Button("Clear search") { query = "" }.buttonStyle(.link)
                } else {
                    if !controller.saveHistory {
                        Text("History is paused. Resume it in Settings.")
                    } else if controller.standaloneRunning && controller.canConfigure {
                        Text("Standalone dictations stay in WhisperFlow unless imported.")
                    } else if controller.state == .off {
                        Text("Enable dictation to save new transcripts here.")
                    } else {
                        Text("Your finished dictations will appear here.")
                    }
                    if canImport { importButton.buttonStyle(.link).foregroundStyle(Tideglass.seafoam) }
                }
            }
            .font(.callout).foregroundStyle(Tideglass.muted).frame(maxWidth: .infinity).padding(.vertical, 22)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(visibleEntries) { entry in
                    HStack(alignment: .top, spacing: 6) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.text).font(.system(size: 14)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Text(entry.detail).font(.caption).foregroundStyle(Tideglass.muted)
                        }
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            if NSPasteboard.general.setString(entry.text, forType: .string) { copied = entry.id }
                        } label: { Image(systemName: copied == entry.id ? "checkmark" : "doc.on.doc").frame(width: 28, height: 28) }
                        .accessibilityLabel("Copy transcript").help("Copy transcript")
                        Button {
                            library.remove(entry.id)
                            importStatus = nil
                            if library.entries.isEmpty { query = "" }
                        } label: { Image(systemName: "trash").frame(width: 28, height: 28) }
                            .accessibilityLabel("Delete transcript").help("Delete transcript")
                    }.buttonStyle(.borderless).padding(.vertical, 13)
                    Divider()
                }
            }
        }
    }

    private var dictionary: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Replace a spoken name or phrase in Vaulty dictations.")
                .font(.callout).foregroundStyle(Tideglass.muted)
            HStack {
                TextField("Spoken phrase", text: $spoken).accessibilityIdentifier("dictation-spoken")
                Image(systemName: "arrow.right").foregroundStyle(Tideglass.muted).accessibilityHidden(true)
                TextField("Write this instead", text: $replacement).accessibilityIdentifier("dictation-replacement")
                Button("Save") {
                    if library.setWord(spoken, replacement: replacement) { spoken = ""; replacement = "" }
                }
                .accessibilityIdentifier("dictation-save-word")
                .disabled(spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.textFieldStyle(.roundedBorder)
            ForEach(library.dictionary.keys.sorted(), id: \.self) { key in
                Divider()
                HStack {
                    Text(key)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(Tideglass.muted)
                    Text(library.dictionary[key] ?? "").foregroundStyle(Tideglass.seafoam)
                    Spacer()
                    Button { spoken = key; replacement = library.dictionary[key] ?? "" } label: { Image(systemName: "pencil").frame(width: 28, height: 28) }
                        .accessibilityLabel("Edit \(key)").help("Edit replacement")
                    Button { library.setWord(key, replacement: nil) } label: { Image(systemName: "trash").frame(width: 28, height: 28) }
                        .accessibilityLabel("Delete \(key)").help("Delete replacement")
                }.buttonStyle(.borderless)
            }
        }
    }
}

struct DictationSettings: View {
    @ObservedObject var controller: DictationController
    var closePanel: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey = ""
    @State private var keyMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Dictation settings").font(.title2.bold())
                Spacer()
                Button("Done") {
                    if let closePanel { closePanel() } else { dismiss() }
                }.keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("dictation-settings-done")
            }
            .scenicHeader(.river, trailing: 84, height: 74)
            VStack(alignment: .leading, spacing: 12) {
                Picker("Engine", selection: Binding(get: { controller.model.isLocal }, set: { controller.model = $0 ? .cohere : .gpt })) {
                    Text("WhisperFlow · Local").tag(true)
                    Text("OpenAI API").tag(false)
                }.pickerStyle(.segmented).accessibilityIdentifier("dictation-engine")
                if controller.model.isLocal {
                    Text("\(controller.model.title) · English · On this Mac")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("Model", selection: $controller.model) {
                        ForEach(DictationModel.allCases.filter { !$0.isLocal }) { Text($0.title).tag($0) }
                    }
                    Text("Each finished recording is sent to OpenAI using your API key.")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        SecureField("OpenAI API key", text: $apiKey)
                        Button("Save key") {
                            do {
                                try DictationKeychain.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
                                apiKey = ""; keyMessage = "Saved in macOS Keychain."
                            } catch { keyMessage = "Couldn’t save the key in macOS Keychain." }
                        }.disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !keyMessage.isEmpty { Text(keyMessage).font(.caption) }
                }
                Divider()
                Toggle("Hold Fn to dictate with Vaulty", isOn: $controller.useFn)
                    .accessibilityIdentifier("dictation-fn")
                    .disabled(controller.standaloneRunning && !controller.useFn)
                if controller.standaloneRunning {
                    Text("Standalone WhisperFlow uses Fn. Stop it first to switch.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .disabled(!controller.canConfigure)
            if !controller.canConfigure {
                Button("Turn off dictation to change these settings") { controller.stop() }
                    .disabled(controller.state == .stopping)
            }
            Divider()
            Toggle("Save the last 500 Vaulty transcripts on this Mac", isOn: $controller.saveHistory)
                .accessibilityIdentifier("dictation-history-toggle")
            if controller.standaloneRunning {
                Text("Standalone WhisperFlow manages its own history.").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(26).frame(width: 470).background(AppBackground()).preferredColorScheme(.dark)
    }
}
