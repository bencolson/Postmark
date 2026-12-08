import AppKit
import SwiftUI

struct GeneralSettingsView: View {
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var updateChecker: UpdateChecker

    @State private var isLoaded = false
    @State private var triageEnabled = false
    @State private var intervalText = ""
    @State private var daysWindowText = ""
    @State private var includeRead = true
    @State private var quietHoursEnabled = false
    @State private var quietStartDate = Self.date(from: "22:00")
    @State private var quietEndDate = Self.date(from: "08:00")
    @State private var saveError: String?
    @State private var debounceTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section("Triage") {
                Toggle("Automatic triage", isOn: $triageEnabled)
                    .toggleStyle(.switch)
                    .onChange(of: triageEnabled) { _, newValue in
                        guard isLoaded else { return }
                        do {
                            try settingsStore.setTriageEnabled(newValue)
                            saveError = nil
                        } catch {
                            saveError = error.localizedDescription
                        }
                    }

                Text(triageSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("Polling") {
                LabeledContent("Poll interval") {
                    HStack(spacing: 6) {
                        TextField("", text: $intervalText)
                            .accessibilityLabel("Poll interval in minutes")
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 64)
                            .onChange(of: intervalText) { _, newValue in
                                let filtered = newValue.filter(\.isNumber)
                                if filtered != newValue { intervalText = filtered }
                                scheduleSave()
                            }
                            .onSubmit { commitPolling() }
                        Text("minutes")
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent("Lookback window") {
                    HStack(spacing: 6) {
                        TextField("", text: $daysWindowText)
                            .accessibilityLabel("Lookback window in days")
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 64)
                            .onChange(of: daysWindowText) { _, newValue in
                                let filtered = newValue.filter(\.isNumber)
                                if filtered != newValue { daysWindowText = filtered }
                                scheduleSave()
                            }
                            .onSubmit { commitPolling() }
                        Text("days")
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("Include already-read messages", isOn: $includeRead)
                    .toggleStyle(.switch)
                    .onChange(of: includeRead) { _, _ in
                        guard isLoaded else { return }
                        savePolling()
                    }
            }

            Section("Quiet Hours") {
                Toggle("Pause during quiet hours", isOn: $quietHoursEnabled)
                    .toggleStyle(.switch)
                    .onChange(of: quietHoursEnabled) { _, _ in
                        guard isLoaded else { return }
                        savePolling()
                    }

                if quietHoursEnabled {
                    LabeledContent("Window") {
                        HStack(spacing: 8) {
                            Text("From")
                                .foregroundStyle(.secondary)
                            DatePicker("", selection: $quietStartDate, displayedComponents: .hourAndMinute)
                                .labelsHidden()
                                .datePickerStyle(.compact)
                                .onChange(of: quietStartDate) { _, _ in
                                    guard isLoaded else { return }
                                    savePolling()
                                }
                            Text("to")
                                .foregroundStyle(.secondary)
                            DatePicker("", selection: $quietEndDate, displayedComponents: .hourAndMinute)
                                .labelsHidden()
                                .datePickerStyle(.compact)
                                .onChange(of: quietEndDate) { _, _ in
                                    guard isLoaded else { return }
                                    savePolling()
                                }
                        }
                    }

                    Text("Pauses automatic polling and Mail alerts during this window. Manual “Triage Now” still works.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                if let saveError {
                    Text(saveError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
            }

            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(
                    get: { settingsStore.launchAtLogin },
                    set: { settingsStore.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.switch)

                Toggle("Open Activity window on launch", isOn: $settingsStore.openActivityOnLaunch)
                    .toggleStyle(.switch)
            }

            Section("Updates") {
                LabeledContent("Version \(updateChecker.versionSummary)") {
                    Button("Check for Updates…") {
                        updateChecker.checkForUpdates()
                    }
                    .controlSize(.small)
                    .disabled(!updateChecker.canCheckForUpdates)
                }

                Toggle("Automatically check for updates", isOn: Binding(
                    get: { updateChecker.automaticallyChecksForUpdates },
                    set: { updateChecker.automaticallyChecksForUpdates = $0 }
                ))
                .toggleStyle(.switch)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: loadRules)
        .onDisappear { commitPolling() }
    }

    private var triageSubtitle: String {
        if !triageEnabled {
            return "Automatic polling and Mail alerts are paused. You can still run manually via “Triage Now” in the menu bar."
        }
        if settingsStore.isDryRun {
            return "Automatic triage is running in dry-run mode (configured under Rules): classifying and logging only, with no Mail actions."
        }
        return "Polls Mail on schedule and runs automatically when new messages arrive."
    }

    // MARK: - Load & auto-save

    private func loadRules() {
        isLoaded = false
        if let rules = RulesStore.shared.load() {
            intervalText = String(rules.polling.intervalMinutes)
            daysWindowText = String(rules.polling.daysWindow)
            includeRead = rules.polling.includeReadOrDefault
            if let qh = rules.polling.quietHours {
                quietHoursEnabled = qh.isEnabled
                quietStartDate = Self.date(from: qh.start)
                quietEndDate = Self.date(from: qh.end)
            } else {
                quietHoursEnabled = false
                quietStartDate = Self.date(from: "22:00")
                quietEndDate = Self.date(from: "08:00")
            }
            triageEnabled = rules.polling.enabled
        } else {
            triageEnabled = settingsStore.triageEnabled
        }
        DispatchQueue.main.async { isLoaded = true }
    }

    private func scheduleSave() {
        guard isLoaded else { return }
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            savePolling()
        }
    }

    private func commitPolling() {
        guard isLoaded else { return }
        debounceTask?.cancel()
        // Normalize displayed fields if left blank or out of range.
        let interval = clamped(Int(intervalText) ?? 30, min: 1, max: 1440)
        let days = clamped(Int(daysWindowText) ?? 7, min: 1, max: 90)
        if intervalText != String(interval) { intervalText = String(interval) }
        if daysWindowText != String(days) { daysWindowText = String(days) }
        savePolling()
    }

    private func savePolling() {
        guard var rules = RulesStore.shared.load() else {
            saveError = "Rules file missing or invalid"
            return
        }
        if let parsedInterval = Int(intervalText), parsedInterval >= 1 {
            rules.polling.intervalMinutes = clamped(parsedInterval, min: 1, max: 1440)
        }
        if let parsedDays = Int(daysWindowText), parsedDays >= 1 {
            rules.polling.daysWindow = clamped(parsedDays, min: 1, max: 90)
        }
        rules.polling.includeRead = includeRead
        rules.polling.quietHours = QuietHours(
            start: Self.hhmm(from: quietStartDate),
            end: Self.hhmm(from: quietEndDate),
            enabled: quietHoursEnabled
        )

        do {
            try RulesStore.shared.save(rules: rules)
            Notifier.shared.setQuietHours(rules.polling.quietHours)
            saveError = nil
            NotificationCenter.default.post(name: SettingsStore.triageSettingDidChange, object: nil)
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func clamped(_ value: Int, min lower: Int, max upper: Int) -> Int {
        Swift.min(Swift.max(value, lower), upper)
    }

    // MARK: - Time formatting

    private static func date(from hhmm: String) -> Date {
        let parts = hhmm.split(separator: ":").compactMap { Int($0) }
        let hour = parts.count >= 1 ? parts[0] : 22
        let minute = parts.count >= 2 ? parts[1] : 0
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour
        comps.minute = minute
        return Calendar.current.date(from: comps) ?? Date()
    }

    private static func hhmm(from date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }
}

#if DEBUG
#Preview("General — Active") {
    GeneralSettingsView()
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: false))
        .environmentObject(UpdateChecker())
        .frame(width: 760, height: 560)
}

#Preview("General — Dry-Run") {
    GeneralSettingsView()
        .environmentObject(SettingsStore.preview(triageEnabled: true, isDryRun: true))
        .environmentObject(UpdateChecker())
        .frame(width: 760, height: 560)
}
#endif
