import SwiftUI

struct SettingsView: View {
    enum Tab: String, CaseIterable {
        case general = "General"
        case providers = "Providers"
        case rules = "Rules"
        case silo = "Silo"

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .providers: return "cpu"
            case .rules: return "tray.full"
            case .silo: return "square.and.arrow.up"
            }
        }
    }

    @EnvironmentObject var settingsStore: SettingsStore
    @State private var selectedTab: Tab

    init(initialTab: Tab = .general) {
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            Group {
                switch selectedTab {
                case .general: GeneralSettingsView()
                case .providers: ProviderSettingsView()
                case .rules: RuleEditorView()
                case .silo: SiloSettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 740, minHeight: 520)
    }

    private var tabBar: some View {
        ZStack {
            HStack(spacing: 6) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    TabBarButton(
                        tab: tab,
                        isSelected: selectedTab == tab,
                        showWarningDot: tab == .rules && settingsStore.isDryRun
                    ) {
                        selectedTab = tab
                    }
                }
            }

            if settingsStore.isDryRun {
                HStack {
                    Spacer()
                    Button {
                        selectedTab = .rules
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                            Text("Dry-Run Active")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(Color.orange.opacity(0.14))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 14)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct TabBarButton: View {
    let tab: SettingsView.Tab
    let isSelected: Bool
    let showWarningDot: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: tab.icon)
                        .font(.system(size: 16, weight: .regular))
                        .symbolVariant(isSelected ? .fill : .none)
                        .frame(height: 18)
                    if showWarningDot {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6, height: 6)
                            .offset(x: 6, y: -2)
                    }
                }
                Text(tab.rawValue)
                    .font(.system(size: 11))
            }
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .frame(width: 76, height: 46)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isSelected ? 0.07 : (hovering ? 0.04 : 0)))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

#if DEBUG
#Preview("Settings — Live") {
    SettingsView()
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: false))
        .environmentObject(UpdateChecker())
        .frame(width: 860, height: 620)
}

#Preview("Settings — Dry-Run Active") {
    SettingsView(initialTab: .rules)
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: true))
        .environmentObject(UpdateChecker())
        .frame(width: 860, height: 620)
}
#endif
