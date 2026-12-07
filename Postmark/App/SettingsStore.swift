import Foundation
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsStore: ObservableObject {
    private let keychain = KeychainService()
    private let isPreview: Bool
    private var previewKeys: [AIProvider: String] = [:]
    private var previewSiloAddress: String?

    @AppStorage("openActivityOnLaunch") var openActivityOnLaunch: Bool = false

    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    @Published private(set) var triageEnabled: Bool = false
    @Published private(set) var isDryRun: Bool = false

    static let triageSettingDidChange = Notification.Name("postmark.triageSettingDidChange")

    init() {
        self.isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        refreshFromRules()
    }

    #if DEBUG
    private init(
        previewTriageEnabled: Bool,
        previewDryRun: Bool,
        apiKeys: [AIProvider: String],
        siloAddress: String?
    ) {
        self.isPreview = true
        self.previewKeys = apiKeys
        self.previewSiloAddress = siloAddress
        self.launchAtLogin = true
        self.triageEnabled = previewTriageEnabled
        self.isDryRun = previewDryRun
        RulesStore.shared.usePreviewRules(
            RulesStore.sampleRules(dryRun: previewDryRun, enabled: previewTriageEnabled)
        )
    }

    static func preview(
        triageEnabled: Bool = true,
        isDryRun: Bool = false,
        apiKeys: [AIProvider: String] = [.openrouter: "sk-or-preview-key"],
        siloAddress: String? = "crew@mail.silo.day"
    ) -> SettingsStore {
        SettingsStore(
            previewTriageEnabled: triageEnabled,
            previewDryRun: isDryRun,
            apiKeys: apiKeys,
            siloAddress: siloAddress
        )
    }
    #endif

    func refreshFromRules() {
        let rules = RulesStore.shared.load()
        triageEnabled = rules?.polling.enabled ?? false
        isDryRun = rules?.isDryRun ?? false
    }

    // MARK: - Launch at login

    func setLaunchAtLogin(_ enabled: Bool) {
        if isPreview {
            launchAtLogin = enabled
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("Failed to update launch at login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: - Provider keys (Keychain)

    func setAPIKey(_ key: String, for provider: AIProvider) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPreview {
            if trimmed.isEmpty {
                previewKeys.removeValue(forKey: provider)
            } else {
                previewKeys[provider] = trimmed
            }
            objectWillChange.send()
            return
        }
        if trimmed.isEmpty {
            keychain.deleteKey(for: provider)
        } else {
            try keychain.setKey(trimmed, for: provider)
        }
        objectWillChange.send()
    }

    func getAPIKey(for provider: AIProvider) -> String? {
        if isPreview { return previewKeys[provider] }
        return keychain.getKey(for: provider)
    }

    func deleteAPIKey(for provider: AIProvider) {
        if isPreview {
            previewKeys.removeValue(forKey: provider)
            objectWillChange.send()
            return
        }
        keychain.deleteKey(for: provider)
        objectWillChange.send()
    }

    // MARK: - Silo inbound address (Keychain)

    func setSiloAddress(_ address: String) throws {
        if isPreview {
            previewSiloAddress = address
            return
        }
        try keychain.setKey(address, label: KeychainService.siloInboundLabel)
    }

    func siloAddress() -> String? {
        if isPreview { return previewSiloAddress }
        return keychain.getKey(label: KeychainService.siloInboundLabel)
    }

    func deleteSiloAddress() {
        if isPreview {
            previewSiloAddress = nil
            return
        }
        keychain.deleteKey(label: KeychainService.siloInboundLabel)
    }

    // MARK: - Rules file shortcuts

    func setProvider(_ provider: AIProvider, model: String) throws {
        guard var rules = RulesStore.shared.load() else { return }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        rules.provider = ProviderSpec(
            type: provider.rawValue,
            model: trimmedModel.isEmpty ? provider.defaultModel : trimmedModel,
            baseURL: nil
        )
        try RulesStore.shared.save(rules: rules)
        NotificationCenter.default.post(name: Self.triageSettingDidChange, object: nil)
    }

    func setTriageEnabled(_ enabled: Bool) throws {
        guard var rules = RulesStore.shared.load() else { return }
        rules.polling.enabled = enabled
        try RulesStore.shared.save(rules: rules)
        triageEnabled = enabled
        NotificationCenter.default.post(name: Self.triageSettingDidChange, object: enabled)
    }

    func setDryRun(_ enabled: Bool) throws {
        guard var rules = RulesStore.shared.load() else { return }
        rules.dryRun = enabled
        try RulesStore.shared.save(rules: rules)
        isDryRun = enabled
        NotificationCenter.default.post(name: Self.triageSettingDidChange, object: nil)
    }

    var pollingIntervalMinutes: Int {
        RulesStore.shared.load()?.polling.intervalMinutes ?? 30
    }

    var daysWindow: Int {
        RulesStore.shared.load()?.polling.daysWindow ?? 7
    }
}
