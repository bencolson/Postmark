import SwiftUI

/// Silo inbound delivery address (Keychain) and document-forwarding controls.
struct SiloSettingsView: View {
    @EnvironmentObject var settingsStore: SettingsStore

    @State private var isLoaded = false
    @State private var deliveryAddress = ""
    @State private var addressStatus: AddressStatus = .idle
    @State private var includeBodyPDF = true
    @State private var enabledTypes: Set<String> = []
    @State private var bodyDocsMode = "shadow"
    @State private var rulesError: String?
    @State private var addressDebounceTask: Task<Void, Never>?

    enum AddressStatus: Equatable {
        case idle, saved, invalid(String)
    }

    private static let knownDocumentTypes = [
        "Call Sheets",
        "Movement Orders",
        "Risk Assessments",
        "Storyboards",
        "Treatments",
        "Specs",
        "Other",
    ]

    private static let placeholder = "REPLACE_WITH_YOUR_Silo_INBOUND_ADDRESS"
    private static let addressRegex = try! NSRegularExpression(
        pattern: "^[A-Za-z0-9._%+-]+@mail\\.silo\\.day$",
        options: [.caseInsensitive]
    )

    var body: some View {
        Form {
            Section {
                LabeledContent("Delivery address") {
                    HStack(spacing: 8) {
                        TextField("", text: $deliveryAddress)
                            .accessibilityLabel("Silo delivery address")
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 280)
                            .onChange(of: deliveryAddress) { _, _ in
                                scheduleAddressSave()
                            }
                            .onSubmit { saveAddress() }

                        if addressStatus == .saved {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }

                if case .invalid(let msg) = addressStatus {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Inbound Email")
            } footer: {
                Text("Eligible production documents are forwarded to this @mail.silo.day address. Stored securely in macOS Keychain.")
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Forward document types")
                        .font(.system(size: 12, weight: .medium))

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(allDocumentTypes, id: \.self) { docType in
                            Toggle(docType, isOn: Binding(
                                get: { enabledTypes.contains(docType) },
                                set: { isOn in
                                    if isOn {
                                        enabledTypes.insert(docType)
                                    } else {
                                        enabledTypes.remove(docType)
                                    }
                                    saveForwardingRules()
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                        }
                    }
                }
                .padding(.vertical, 2)

                Toggle("Include message body as PDF", isOn: $includeBodyPDF)
                    .toggleStyle(.switch)
                    .onChange(of: includeBodyPDF) { _, _ in
                        guard isLoaded else { return }
                        saveForwardingRules()
                    }

                Picker("Inline body documents", selection: $bodyDocsMode) {
                    Text("Off").tag("off")
                    Text("Dry-run (log only)").tag("shadow")
                    Text("Live (forward PDF)").tag("live")
                }
                .onChange(of: bodyDocsMode) { _, _ in
                    guard isLoaded else { return }
                    saveForwardingRules()
                }

                Text("Detects production docs sent directly in the email body (like HTML call sheets) when no file is attached.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if let rulesError {
                    Text(rulesError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Document Forwarding")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onDisappear {
            if isLoaded {
                addressDebounceTask?.cancel()
                saveAddress()
            }
        }
    }

    private var allDocumentTypes: [String] {
        let extras = enabledTypes.filter { !Self.knownDocumentTypes.contains($0) }.sorted()
        return Self.knownDocumentTypes + extras
    }

    private func load() {
        isLoaded = false
        deliveryAddress = settingsStore.siloAddress() ?? ""
        addressStatus = .idle

        if let rules = RulesStore.shared.load() {
            enabledTypes = Set(rules.attachment.forward.onlyTypes)
            includeBodyPDF = rules.attachment.forward.includeBodyPDFOrDefault
            bodyDocsMode = rules.attachment.bodyDocsOrDefault.mode.lowercased()
            if !["off", "shadow", "live"].contains(bodyDocsMode) {
                bodyDocsMode = "off"
            }
        }
        DispatchQueue.main.async { isLoaded = true }
    }

    private func scheduleAddressSave() {
        guard isLoaded else { return }
        addressDebounceTask?.cancel()
        addressDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            saveAddress()
        }
    }

    private func saveAddress() {
        let trimmed = deliveryAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != Self.placeholder else {
            addressStatus = .invalid("Replace the placeholder with a real @mail.silo.day address.")
            return
        }
        guard trimmed.isEmpty || Self.isValidAddress(trimmed) else {
            addressStatus = .invalid("Enter a full address ending in @mail.silo.day.")
            return
        }
        do {
            if trimmed.isEmpty {
                settingsStore.deleteSiloAddress()
            } else {
                try settingsStore.setSiloAddress(trimmed)
            }
            addressStatus = .saved
            let captured = deliveryAddress
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                if deliveryAddress == captured && addressStatus == .saved {
                    addressStatus = .idle
                }
            }
        } catch {
            addressStatus = .invalid(error.localizedDescription)
        }
    }

    private func saveForwardingRules() {
        guard var rules = RulesStore.shared.load() else {
            rulesError = "Rules file missing or invalid"
            return
        }
        let ordered = allDocumentTypes.filter { enabledTypes.contains($0) }
        rules.attachment.forward.onlyTypes = ordered
        rules.attachment.forward.includeBodyPDF = includeBodyPDF
        var bodyDocs = rules.attachment.bodyDocsOrDefault
        bodyDocs.mode = bodyDocsMode
        rules.attachment.bodyDocs = bodyDocs

        do {
            try RulesStore.shared.save(rules: rules)
            rulesError = nil
            NotificationCenter.default.post(name: SettingsStore.triageSettingDidChange, object: nil)
        } catch {
            rulesError = error.localizedDescription
        }
    }

    private static func isValidAddress(_ address: String) -> Bool {
        let range = NSRange(address.startIndex..., in: address)
        return addressRegex.firstMatch(in: address, options: [], range: range) != nil
    }
}

#if DEBUG
#Preview("Silo") {
    SiloSettingsView()
        .environmentObject(SettingsStore.preview(siloAddress: "crew@mail.silo.day"))
        .frame(width: 760, height: 520)
}
#endif
