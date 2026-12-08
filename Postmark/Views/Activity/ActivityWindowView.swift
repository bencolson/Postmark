import SwiftUI

/// Live view over the activity journal: filter chips, search, follow-latest
/// auto-scroll, Clear (memory buffer only), and Reveal Log File.
struct ActivityWindowView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case mail = "Mail"
        case classify = "Classify"
        case actions = "Actions"
        case silo = "Silo"
        case errors = "Errors"

        var id: String { rawValue }
    }

    @ObservedObject private var log: ActivityLog
    @EnvironmentObject private var settingsStore: SettingsStore
    @State private var filter: Filter = .all
    @State private var search = ""
    @State private var followLatest = true

    @MainActor
    init(log: ActivityLog) {
        _log = ObservedObject(initialValue: log)
    }

    private var errorCount: Int {
        log.entries.reduce(0) { count, entry in
            count + ((entry.kind == .error || entry.level == .error) ? 1 : 0)
        }
    }

    private var filteredEntries: [ActivityLog.Entry] {
        log.entries.filter { entry in
            if !search.isEmpty {
                let haystack = "\(entry.message) \(entry.messageID ?? "")".lowercased()
                guard haystack.contains(search.lowercased()) else { return false }
            }
            switch filter {
            case .all:
                return true
            case .mail:
                return entry.kind == .poll
            case .classify:
                return entry.kind == .classify
            case .actions:
                return entry.kind == .action
            case .silo:
                return entry.kind == .silo
            case .errors:
                return entry.kind == .error || entry.level == .error
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if settingsStore.isDryRun {
                dryRunBanner
                Divider()
            }
            headerBar
            Divider()
            if filteredEntries.isEmpty {
                emptyState
            } else {
                entriesList
            }
        }
    }

    private var dryRunBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Dry-run active")
                .fontWeight(.semibold)
            Text("Classifying and logging only — no Mail actions, Silo forwards, or cooldown updates.")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Header (search + controls, plus dedicated filter chip strip)

    private var headerBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("Filter activity…", text: $search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
                .frame(minWidth: 180, maxWidth: 280)

                Spacer()

                Toggle("Follow latest", isOn: $followLatest)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()

                Button("Clear") {
                    log.clear()
                }
                .controlSize(.small)
                .disabled(log.entries.isEmpty)
                .help("Clears the in-memory log — the log file on disk is untouched")

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([log.fileURL])
                } label: {
                    Label("Log File", systemImage: "doc.text")
                }
                .controlSize(.small)
                .help("Reveal activity.log in Finder")
            }

            HStack(spacing: 6) {
                ForEach(Filter.allCases) { item in
                    FilterChip(
                        title: item.rawValue,
                        accent: chipColor(item),
                        badgeCount: item == .errors ? errorCount : nil,
                        isSelected: filter == item
                    ) {
                        filter = item
                    }
                }

                Spacer(minLength: 8)

                Text(entryCountLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var entryCountLabel: String {
        let total = log.entries.count
        let shown = filteredEntries.count
        if filter == .all && search.isEmpty {
            return "\(total) \(total == 1 ? "entry" : "entries")"
        }
        return "\(shown) of \(total)"
    }

    // MARK: - List & empty state

    private var emptyState: some View {
        ContentUnavailableView {
            Label(
                log.entries.isEmpty ? "No Activity Yet" : "No Matching Entries",
                systemImage: log.entries.isEmpty ? "tray" : "line.3.horizontal.decrease.circle"
            )
        } description: {
            Text(
                log.entries.isEmpty
                    ? "Triage polls, classifications, Mail actions, and Silo forwards will appear here."
                    : "Try switching the filter chip or clearing your search."
            )
        } actions: {
            if filter != .all || !search.isEmpty {
                Button("Reset Filters") {
                    filter = .all
                    search = ""
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var entriesList: some View {
        ScrollViewReader { proxy in
            List(filteredEntries) { entry in
                row(entry)
                    .id(entry.id)
            }
            .listStyle(.inset)
            .alternatingRowBackgrounds()
            .onChange(of: log.entries.count) { _, _ in
                scrollToLatest(using: proxy)
            }
            .onAppear {
                scrollToLatest(using: proxy)
            }
        }
    }

    private func scrollToLatest(using proxy: ScrollViewProxy) {
        guard followLatest, let last = filteredEntries.last else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    private func row(_ entry: ActivityLog.Entry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .trailing)

            Text(entry.kind.rawValue.uppercased())
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 56)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(kindColor(entry.kind)))

            Text(entry.message)
                .font(.system(size: 12))
                .foregroundStyle(levelColor(entry.level))
                .lineLimit(2)
                .textSelection(.enabled)

            Spacer(minLength: 4)

            if let messageID = entry.messageID {
                Text(messageID)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .frame(maxWidth: 180, alignment: .trailing)
                    .help(messageID)
            }
        }
        .padding(.vertical, 1)
    }

    // MARK: - Colors

    private func chipColor(_ filter: Filter) -> Color {
        switch filter {
        case .all: return .accentColor
        case .mail: return Color(nsColor: .systemBlue)
        case .classify: return Color(nsColor: .systemPurple)
        case .actions: return Color(nsColor: .systemOrange)
        case .silo: return Color(nsColor: .systemIndigo)
        case .errors: return Color(nsColor: .systemRed)
        }
    }

    private func kindColor(_ kind: ActivityLog.Kind) -> Color {
        switch kind {
        case .app: return .gray
        case .poll: return Color(nsColor: .systemBlue).opacity(0.85)
        case .classify: return Color(nsColor: .systemPurple).opacity(0.85)
        case .action: return Color(nsColor: .systemOrange).opacity(0.85)
        case .silo: return Color(nsColor: .systemIndigo).opacity(0.85)
        case .error: return Color(nsColor: .systemRed).opacity(0.85)
        }
    }

    private func levelColor(_ level: ActivityLog.Level) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .primary
        case .warn: return Color(nsColor: .systemOrange)
        case .error: return Color(nsColor: .systemRed)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

private struct FilterChip: View {
    let title: String
    let accent: Color
    let badgeCount: Int?
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)

                if let count = badgeCount, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? accent : .white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(isSelected ? Color.white : accent)
                        )
                }
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isSelected ? accent : Color.primary.opacity(hovering ? 0.08 : 0.04))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSelected ? Color.clear : Color.primary.opacity(0.09),
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
    }
}

#if DEBUG
#Preview("Activity — Live") {
    ActivityWindowView(log: .preview())
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: false))
        .frame(width: 780, height: 520)
}

#Preview("Activity — Dry-Run") {
    ActivityWindowView(log: .preview())
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: true))
        .frame(width: 780, height: 520)
}

#Preview("Activity — Compact Width") {
    ActivityWindowView(log: .preview())
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: false))
        .frame(width: 640, height: 420)
}
#endif
