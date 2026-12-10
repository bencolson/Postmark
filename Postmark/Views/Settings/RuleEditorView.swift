import SwiftUI

/// Redesigned Rules editor with a highlighted Dry-run toggle, Categories | Prompts
/// sub-tabs, master-detail rule editing, and automatic persistence.
struct RuleEditorView: View {
    enum SubTab: String, CaseIterable, Identifiable {
        case categories = "Categories"
        case prompts = "Prompts"
        var id: String { rawValue }
    }

    enum Selection: Hashable {
        case rule(Int)
        case fallback
    }

    enum SaveState: Equatable {
        case idle
        case saved
        case warning(String)
        case failed(String)
    }

    @EnvironmentObject var settingsStore: SettingsStore

    @State private var rules: PostmarkRules?
    @State private var loadError: String?
    @State private var subTab: SubTab = .categories
    @State private var selection: Selection = .rule(0)
    @State private var saveState: SaveState = .idle
    @State private var debounceTask: Task<Void, Never>?

    // Inspector UI state for the currently selected rule/fallback so users can
    // switch to "Move to mailbox" or "Forward" before finishing typing an address/name.
    @State private var moveMode = false
    @State private var moveMailboxText = ""
    @State private var forwardEnabled = false
    @State private var forwardAddressText = ""
    @State private var isSyncingInspector = false

    private static let defaultDraftPrompt = """
    Draft a concise, polite reply to the incoming email.

    Output valid JSON only:
    {
      "suggested_reply": "Draft reply here"
    }
    """

    var body: some View {
        VStack(spacing: 0) {
            dryRunHeader
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)

            subTabBar
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            Divider()

            if let loadError {
                ContentUnavailableView(
                    "Could not load rules",
                    systemImage: "exclamationmark.triangle",
                    description: Text(loadError)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rules != nil {
                switch subTab {
                case .categories:
                    categoriesSplitView
                case .prompts:
                    promptsView
                }
            } else {
                ProgressView("Loading rules…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear(perform: load)
        .onDisappear { flushPendingSave() }
    }

    // MARK: - Dry-run header

    private var dryRunHeader: some View {
        let active = settingsStore.isDryRun
        return HStack(spacing: 12) {
            Image(systemName: active ? "exclamationmark.triangle.fill" : "testtube.2")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(active ? Color.orange : Color.secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(active ? "Dry-Run Active" : "Dry-run mode")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(active ? Color.orange : Color.primary)
                Text(active
                     ? "Classifies and logs only — no Mail moves, read states, drafts, Silo forwards, or cooldown updates."
                     : "Test rule and prompt changes safely without modifying Mail or forwarding to Silo.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Toggle("Dry-run mode", isOn: Binding(
                get: { settingsStore.isDryRun },
                set: { newValue in
                    do {
                        try settingsStore.setDryRun(newValue)
                        rules?.dryRun = newValue
                        saveState = .saved
                        clearSavedSoon()
                    } catch {
                        saveState = .failed(error.localizedDescription)
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(active ? Color.orange.opacity(0.13) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(active ? Color.orange.opacity(0.5) : Color.primary.opacity(0.08), lineWidth: active ? 1.5 : 1)
        )
    }

    // MARK: - Sub-tab bar

    private var subTabBar: some View {
        HStack {
            Picker("Section", selection: $subTab) {
                ForEach(SubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)

            Spacer()

            saveStatusView
        }
    }

    @ViewBuilder
    private var saveStatusView: some View {
        switch saveState {
        case .idle:
            EmptyView()
        case .saved:
            Label("Saved", systemImage: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.green)
        case .warning(let msg):
            Label(msg, systemImage: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        case .failed(let msg):
            Label(msg, systemImage: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
        }
    }

    // MARK: - Categories master-detail

    private var categoriesSplitView: some View {
        HStack(spacing: 0) {
            categorySidebar
                .frame(width: 240)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider()

            categoryInspector
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var categorySidebar: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if let currentRules = rules {
                        ForEach(currentRules.rules.indices, id: \.self) { index in
                            let rule = currentRules.rules[index]
                            sidebarRow(
                                title: rule.label.isEmpty ? rule.id : rule.label,
                                badge: rule.id,
                                summary: actionSummary(rule.action),
                                isSelected: selection == .rule(index)
                            ) {
                                select(.rule(index))
                            }
                        }

                        Divider()
                            .padding(.vertical, 6)

                        sidebarRow(
                            title: "Fallback",
                            badge: "unmatched",
                            summary: actionSummary(currentRules.fallback.action),
                            isSelected: selection == .fallback
                        ) {
                            select(.fallback)
                        }
                    }
                }
                .padding(10)
            }

            Divider()

            HStack(spacing: 6) {
                Button(action: addRule) {
                    Image(systemName: "plus")
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .help("Add category")

                Button(action: removeSelectedRule) {
                    Image(systemName: "minus")
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .disabled(!canRemoveSelectedRule)
                .help("Remove selected category")

                Spacer()

                if let count = rules?.rules.count {
                    Text("\(count) \(count == 1 ? "rule" : "rules")")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private func sidebarRow(
        title: String,
        badge: String,
        summary: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(badge)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(isSelected ? Color.white.opacity(0.18) : Color.primary.opacity(0.06))
                        )
                }

                Text(summary)
                    .font(.system(size: 10))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.82) : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var categoryInspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                switch selection {
                case .rule(let index):
                    if let currentRules = rules, currentRules.rules.indices.contains(index) {
                        identityCard(index: index)
                        inboxActionCard
                        additionalActionsCard
                    }
                case .fallback:
                    fallbackHeaderCard
                    inboxActionCard
                    additionalActionsCard
                }
            }
            .padding(16)
        }
    }

    private func identityCard(index: Int) -> some View {
        InspectorCard(title: "Category") {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Label")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 90, alignment: .leading)

                    TextField("", text: Binding(
                        get: { rules?.rules[safe: index]?.label ?? "" },
                        set: { newValue in
                            guard rules?.rules.indices.contains(index) == true else { return }
                            rules?.rules[index].label = newValue
                            scheduleSave()
                        }
                    ))
                    .accessibilityLabel("Category label")
                    .textFieldStyle(.roundedBorder)
                }

                GridRow {
                    Text("Category ID")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 90, alignment: .leading)

                    TextField("", text: Binding(
                        get: { rules?.rules[safe: index]?.id ?? "" },
                        set: { newValue in
                            guard rules?.rules.indices.contains(index) == true else { return }
                            rules?.rules[index].id = newValue.trimmingCharacters(in: .whitespaces)
                            scheduleSave()
                        }
                    ))
                    .accessibilityLabel("Category ID")
                    .font(.system(size: 12, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                }
            }

            Text("The classifier prompt outputs this ID to route a message to this rule.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private var fallbackHeaderCard: some View {
        InspectorCard(title: "Fallback Rule") {
            Text("Applied when the classifier returns an unexpected value that does not match any configured category ID.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private var inboxActionCard: some View {
        InspectorCard(title: "Inbox Action") {
            Picker("Inbox Action", selection: $moveMode) {
                Text("Leave in Inbox").tag(false)
                Text("Move to mailbox").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: moveMode) { _, shouldMove in
                guard !isSyncingInspector else { return }
                updateCurrentAction { action in
                    if shouldMove {
                        let trimmed = moveMailboxText.trimmingCharacters(in: .whitespacesAndNewlines)
                        action.move = trimmed.isEmpty ? nil : trimmed
                        action.leave = false
                    } else {
                        action.move = nil
                        action.leave = true
                    }
                }
                if shouldMove && moveMailboxText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    saveState = .warning("Enter a mailbox name to move matching messages")
                } else {
                    saveImmediately()
                }
            }

            if moveMode {
                HStack(spacing: 8) {
                    Text("Mailbox")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .leading)
                    TextField("", text: $moveMailboxText)
                        .accessibilityLabel("Destination mailbox")
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: moveMailboxText) { _, newValue in
                            guard !isSyncingInspector else { return }
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            updateCurrentAction { action in
                                action.move = trimmed.isEmpty ? nil : trimmed
                                action.leave = trimmed.isEmpty
                            }
                            if trimmed.isEmpty {
                                saveState = .warning("Enter a mailbox name to move matching messages")
                            } else {
                                scheduleSave()
                            }
                        }
                        .onSubmit { saveImmediately() }
                }
                .padding(.top, 2)
            }
        }
    }

    private var additionalActionsCard: some View {
        InspectorCard(title: "Additional Actions") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Mark as read", isOn: Binding(
                    get: { currentAction?.markRead == true },
                    set: { newValue in
                        updateCurrentAction { $0.markRead = newValue }
                        saveImmediately()
                    }
                ))
                .toggleStyle(.switch)

                Divider().opacity(0.5)

                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Draft a reply (saved to Drafts, never sent)", isOn: Binding(
                        get: { currentAction?.draftReply == true },
                        set: { newValue in
                            updateCurrentAction { action in
                                action.draftReply = newValue
                                if newValue, (action.draftPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    action.draftPrompt = Self.defaultDraftPrompt
                                }
                            }
                            saveImmediately()
                        }
                    ))
                    .toggleStyle(.switch)

                    if currentAction?.draftReply == true {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Reply instructions (email content is automatically supplied in an isolated data block)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)

                            TextEditor(text: Binding(
                                get: { currentAction?.draftPrompt ?? "" },
                                set: { newValue in
                                    updateCurrentAction { $0.draftPrompt = newValue }
                                    scheduleSave()
                                }
                            ))
                            .font(.system(size: 11, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(minHeight: 110)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                        }
                    }
                }

                Divider().opacity(0.5)

                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Forward message & attachments", isOn: $forwardEnabled)
                        .toggleStyle(.switch)
                        .onChange(of: forwardEnabled) { _, enabled in
                            guard !isSyncingInspector else { return }
                            if enabled {
                                let trimmed = forwardAddressText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.contains("@") {
                                    updateCurrentAction { $0.forwardTo = trimmed }
                                    saveImmediately()
                                } else {
                                    saveState = .warning("Enter a valid email address to forward to")
                                }
                            } else {
                                forwardAddressText = ""
                                updateCurrentAction { $0.forwardTo = nil }
                                saveImmediately()
                            }
                        }

                    if forwardEnabled {
                        HStack(spacing: 8) {
                            Text("Forward to")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(width: 68, alignment: .leading)
                            TextField("", text: $forwardAddressText)
                                .accessibilityLabel("Forward email address")
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: forwardAddressText) { _, newValue in
                                    guard !isSyncingInspector else { return }
                                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if trimmed.isEmpty {
                                        updateCurrentAction { $0.forwardTo = nil }
                                        saveState = .warning("Enter a valid email address to forward to")
                                    } else if !trimmed.contains("@") {
                                        saveState = .warning("Forward address must contain @")
                                    } else {
                                        updateCurrentAction { $0.forwardTo = trimmed }
                                        scheduleSave()
                                    }
                                }
                                .onSubmit { saveImmediately() }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Prompts sub-tab

    private var promptsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let currentRules = rules {
                    InspectorCard(title: "Message Classifier Prompt") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text("Expected output:")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                ForEach(currentRules.rules.map(\.id), id: \.self) { id in
                                    Text(id)
                                        .font(.system(size: 10, design: .monospaced))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                }
                            }

                            Text("Sent as system instructions; email subject, sender, and body are supplied automatically in an isolated untrusted-data block.")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)

                            TextEditor(text: Binding(
                                get: { rules?.classifier.prompt ?? "" },
                                set: { newValue in
                                    rules?.classifier.prompt = newValue
                                    scheduleSave()
                                }
                            ))
                            .font(.system(size: 11, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(minHeight: 190)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                        }
                    }

                    InspectorCard(title: "Attachment Classifier Prompt") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Returns a JSON array of {filename, category, date}. Email metadata and attachment list are supplied automatically in an isolated untrusted-data block.")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)

                            TextEditor(text: Binding(
                                get: { rules?.attachment.prompt ?? "" },
                                set: { newValue in
                                    rules?.attachment.prompt = newValue
                                    scheduleSave()
                                }
                            ))
                            .font(.system(size: 11, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(minHeight: 220)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: - Selection & mutations

    private var currentAction: Action? {
        guard let rules else { return nil }
        switch selection {
        case .rule(let index):
            return rules.rules[safe: index]?.action
        case .fallback:
            return rules.fallback.action
        }
    }

    private func updateCurrentAction(_ mutate: (inout Action) -> Void) {
        guard var updated = rules else { return }
        switch selection {
        case .rule(let index):
            guard updated.rules.indices.contains(index) else { return }
            mutate(&updated.rules[index].action)
        case .fallback:
            mutate(&updated.fallback.action)
        }
        rules = updated
    }

    private func select(_ newSelection: Selection) {
        flushPendingSave()
        selection = newSelection
        syncInspectorFromSelection()
    }

    private func syncInspectorFromSelection() {
        isSyncingInspector = true
        let action = currentAction
        let move = action?.move?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        moveMode = !move.isEmpty
        moveMailboxText = move

        let fwd = action?.forwardTo?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        forwardEnabled = !fwd.isEmpty
        forwardAddressText = fwd

        DispatchQueue.main.async { isSyncingInspector = false }
    }

    private var canRemoveSelectedRule: Bool {
        guard let count = rules?.rules.count, count > 1 else { return false }
        if case .rule = selection { return true }
        return false
    }

    private func addRule() {
        guard var updated = rules else { return }
        let existingIDs = Set(updated.rules.map(\.id))
        var n = 1
        while existingIDs.contains("category-\(n)") { n += 1 }
        let newRule = Rule(
            id: "category-\(n)",
            label: "New Category",
            action: Action(markRead: false, move: nil, leave: true, draftReply: false, draftPrompt: nil, forwardTo: nil)
        )
        updated.rules.append(newRule)
        rules = updated
        let newIndex = updated.rules.count - 1
        selection = .rule(newIndex)
        syncInspectorFromSelection()
        saveImmediately()
    }

    private func removeSelectedRule() {
        guard var updated = rules, updated.rules.count > 1 else { return }
        guard case .rule(let index) = selection, updated.rules.indices.contains(index) else { return }
        updated.rules.remove(at: index)
        rules = updated
        let nextIndex = min(index, updated.rules.count - 1)
        selection = .rule(nextIndex)
        syncInspectorFromSelection()
        saveImmediately()
    }

    private func actionSummary(_ action: Action) -> String {
        var parts: [String] = []
        if let move = action.move?.trimmingCharacters(in: .whitespacesAndNewlines), !move.isEmpty {
            parts.append("Move → \(move)")
        } else {
            parts.append("Leave in Inbox")
        }
        if action.markRead == true { parts.append("Mark read") }
        if action.draftReply == true { parts.append("Draft reply") }
        if let fwd = action.forwardTo?.trimmingCharacters(in: .whitespacesAndNewlines), !fwd.isEmpty {
            parts.append("Forward")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Load & auto-save

    private func load() {
        loadError = nil
        let loaded = RulesStore.shared.load()
        rules = loaded
        if loaded == nil {
            loadError = "PostmarkRules.json may be missing or invalid. Delete the file and relaunch to reset it."
            return
        }
        if case .rule(let index) = selection, !(loaded?.rules.indices.contains(index) ?? false) {
            selection = .rule(0)
        }
        syncInspectorFromSelection()
    }

    private func scheduleSave() {
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            saveImmediately()
        }
    }

    private func flushPendingSave() {
        guard debounceTask != nil else { return }
        debounceTask?.cancel()
        debounceTask = nil
        saveImmediately()
    }

    private func saveImmediately() {
        debounceTask?.cancel()
        debounceTask = nil
        guard var toSave = rules else { return }

        // Preserve latest polling/provider/attachment/dryRun fields modified on other tabs.
        if let latest = RulesStore.shared.load() {
            toSave.polling = latest.polling
            toSave.provider = latest.provider
            toSave.attachment.forward = latest.attachment.forward
            toSave.attachment.bodyDocs = latest.attachment.bodyDocs
            toSave.dryRun = latest.dryRun
        }

        if let validationMessage = validateForSave(toSave) {
            saveState = .warning(validationMessage)
            return
        }

        do {
            try RulesStore.shared.save(rules: toSave)
            saveState = .saved
            NotificationCenter.default.post(name: SettingsStore.triageSettingDidChange, object: nil)
            clearSavedSoon()
        } catch {
            saveState = .failed(error.localizedDescription)
        }
    }

    private func validateForSave(_ candidate: PostmarkRules) -> String? {
        let ids = candidate.rules.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) }
        if ids.contains(where: \.isEmpty) {
            return "Category ID cannot be empty"
        }
        if Set(ids).count != ids.count {
            return "Category IDs must be unique"
        }
        if candidate.classifier.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Message classifier prompt cannot be empty"
        }
        if candidate.attachment.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Attachment classifier prompt cannot be empty"
        }
        let allActions = candidate.rules.map(\.action) + [candidate.fallback.action]
        for action in allActions {
            if action.draftReply == true,
               (action.draftPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Draft reply requires a prompt"
            }
            if let fwd = action.forwardTo?.trimmingCharacters(in: .whitespacesAndNewlines),
               !fwd.isEmpty, !fwd.contains("@") {
                return "Forward address must contain @"
            }
        }
        return nil
    }

    private func clearSavedSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if saveState == .saved {
                saveState = .idle
            }
        }
    }
}

private struct InspectorCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

#if DEBUG
#Preview("Rules — Live") {
    RuleEditorView()
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: false))
        .frame(width: 860, height: 600)
}

#Preview("Rules — Dry-Run Active") {
    RuleEditorView()
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: true))
        .frame(width: 860, height: 600)
}
#endif
