import SwiftUI

/// Configures the active LLM provider + model (stored in `PostmarkRules.json`)
/// and Keychain-backed API keys for OpenRouter, OpenAI, and Anthropic.
struct ProviderSettingsView: View {
    @EnvironmentObject var settingsStore: SettingsStore

    @State private var isLoaded = false
    @State private var selectedProvider: AIProvider = .openrouter
    @State private var model: String = AIProvider.openrouter.defaultModel
    @State private var saveError: String?
    @State private var debounceTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $selectedProvider) {
                    ForEach(AIProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .onChange(of: selectedProvider) { oldProvider, newProvider in
                    guard isLoaded else { return }
                    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || trimmed == oldProvider.defaultModel {
                        model = newProvider.defaultModel
                    }
                    saveActiveProvider()
                }

                LabeledContent("Model") {
                    TextField(selectedProvider.defaultModel, text: $model)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                        .onChange(of: model) { _, _ in
                            scheduleModelSave()
                        }
                        .onSubmit {
                            saveActiveProvider()
                        }
                }

                if (settingsStore.getAPIKey(for: selectedProvider) ?? "").isEmpty {
                    Label("Add an API key for \(selectedProvider.displayName) below to run triage.", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }

                if let saveError {
                    Text(saveError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Active Model")
            } footer: {
                Text("Used for message classification, attachment classification, and reply drafts. Changes save automatically.")
            }

            Section {
                ForEach(AIProvider.allCases) { provider in
                    LabeledContent(provider.displayName) {
                        AutoSaveKeyField(provider: provider)
                    }
                }
            } header: {
                Text("API Keys")
            } footer: {
                Text("API keys are stored securely in macOS Keychain and never written to the rules file.")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onDisappear { saveActiveProviderIfLoaded() }
    }

    private func load() {
        isLoaded = false
        if let rules = RulesStore.shared.load() {
            let provider = rules.provider.provider
            selectedProvider = provider
            // If migrating from a removed provider (e.g. litellm), keep the model
            // only if it looks valid for the resolved provider; otherwise use default.
            let wasRemovedProvider = AIProvider(rawValue: rules.provider.type) == nil
            if wasRemovedProvider || rules.provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                model = provider.defaultModel
            } else {
                model = rules.provider.model
            }
        }
        DispatchQueue.main.async { isLoaded = true }
    }

    private func scheduleModelSave() {
        guard isLoaded else { return }
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            saveActiveProvider()
        }
    }

    private func saveActiveProviderIfLoaded() {
        guard isLoaded else { return }
        debounceTask?.cancel()
        saveActiveProvider()
    }

    private func saveActiveProvider() {
        do {
            try settingsStore.setProvider(selectedProvider, model: model)
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}

/// Auto-saving Keychain-backed API key field.
private struct AutoSaveKeyField: View {
    let provider: AIProvider
    @EnvironmentObject var settingsStore: SettingsStore

    @State private var isLoaded = false
    @State private var value = ""
    @State private var status: Status = .idle
    @State private var debounceTask: Task<Void, Never>?

    enum Status: Equatable {
        case idle, saved, failed
    }

    var body: some View {
        HStack(spacing: 8) {
            SecureField(provider.apiKeyPlaceholder, text: $value)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .onChange(of: value) { _, _ in
                    scheduleSave()
                }
                .onSubmit {
                    saveNow()
                }

            if !value.isEmpty {
                Button {
                    value = ""
                    saveNow()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear API key")
            }

            Group {
                switch status {
                case .idle:
                    EmptyView()
                case .saved:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .failed:
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                }
            }
            .frame(width: 16)
        }
        .onAppear {
            isLoaded = false
            value = settingsStore.getAPIKey(for: provider) ?? ""
            DispatchQueue.main.async { isLoaded = true }
        }
        .onDisappear {
            if isLoaded {
                debounceTask?.cancel()
                saveNow()
            }
        }
    }

    private func scheduleSave() {
        guard isLoaded else { return }
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    private func saveNow() {
        do {
            try settingsStore.setAPIKey(value, for: provider)
            status = .saved
            let captured = value
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                if value == captured && status == .saved {
                    status = .idle
                }
            }
        } catch {
            status = .failed
        }
    }
}

#if DEBUG
#Preview("Providers — Configured") {
    ProviderSettingsView()
        .environmentObject(SettingsStore.preview(apiKeys: [
            .openrouter: "sk-or-preview-key",
            .openai: "sk-preview-key",
        ]))
        .frame(width: 760, height: 480)
}

#Preview("Providers — Missing Key") {
    ProviderSettingsView()
        .environmentObject(SettingsStore.preview(apiKeys: [:]))
        .frame(width: 760, height: 480)
}
#endif
