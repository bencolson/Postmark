import AppKit
import Combine
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var settingsWindow: NSWindow?
    private var activityWindow: NSWindow?

    private var triageNowItem: NSMenuItem!
    private var enableTriageItem: NSMenuItem!
    private var dryRunStatusItem: NSMenuItem!
    private var digestItem: NSMenuItem!
    private var checkUpdatesItem: NSMenuItem!

    private var pollTimer: Timer?
    private var lastRun: TriageRun?
    private var isBusy = false
    private var hadErrors = false
    private var canCheckUpdatesCancellable: AnyCancellable?

    let settingsStore = SettingsStore()
    private let triage = TriageCoordinator()
    private let updateChecker = UpdateChecker()
    private var mailKitTrigger: TriageTrigger?

    // MARK: - Icon state machine (viewfinder-envelope family)

    private enum IconState {
        case disabled     // automatic triage off
        case idle         // armed, nothing pending
        case busy         // polling
        case digest       // results waiting
        case error        // last run had failures
    }

    private var iconState: IconState = .disabled {
        didSet {
            guard oldValue != iconState else { return }
            applyIconState(iconState)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.windows.forEach { $0.close() }

        ActivityLog.shared.record("Postmark launched", kind: .app)
        _ = AnalysisStore.shared // create/migrate the SQLite store at startup
        setupMenuBar()
        observeUpdateState()
        observeTriageSettingChanges()
        bindTriage()
        refreshTriageMenuState()
        schedulePoll()

        // Fast path: MailKit signals from the PostmarkMail appex (when enabled).
        // The scheduled poll above stays the backstop (when polling is enabled).
        let trigger = TriageTrigger(coordinator: triage)
        trigger.start()
        mailKitTrigger = trigger

        if settingsStore.openActivityOnLaunch {
            openActivity()
        }

        Task {
            await Notifier.shared.requestAuthorizationIfNeeded()
        }
    }

    // MARK: - Menu bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        triageNowItem = NSMenuItem(title: "Triage Now", action: #selector(triageNow), keyEquivalent: "t")
        triageNowItem.target = self

        enableTriageItem = NSMenuItem(title: "Automatic Triage", action: #selector(toggleTriage), keyEquivalent: "")
        enableTriageItem.target = self

        dryRunStatusItem = NSMenuItem(title: "Dry-Run Active (no Mail actions)", action: nil, keyEquivalent: "")
        dryRunStatusItem.isEnabled = false
        dryRunStatusItem.isHidden = true

        digestItem = NSMenuItem(title: "No runs yet", action: nil, keyEquivalent: "")
        digestItem.isEnabled = false

        checkUpdatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpdatesItem.target = self

        statusMenu = NSMenu()
        statusMenu.addItem(triageNowItem)
        statusMenu.addItem(enableTriageItem)
        statusMenu.addItem(dryRunStatusItem)
        statusMenu.addItem(digestItem)
        #if DEBUG
        let clearAnalysisItem = NSMenuItem(
            title: "Clear Cooldown & Analysis",
            action: #selector(clearAnalysis),
            keyEquivalent: ""
        )
        clearAnalysisItem.target = self
        statusMenu.addItem(clearAnalysisItem)
        #endif
        statusMenu.addItem(NSMenuItem.separator())
        statusMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        let activityItem = NSMenuItem(title: "Activity…", action: #selector(openActivity), keyEquivalent: "a")
        activityItem.keyEquivalentModifierMask = [.command, .shift]
        statusMenu.addItem(activityItem)
        statusMenu.addItem(checkUpdatesItem)
        statusMenu.addItem(NSMenuItem.separator())
        statusMenu.addItem(NSMenuItem(title: "Quit Postmark", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        if let button = statusItem.button {
            let glyph = MenuBarGlyph.image()
            glyph.isTemplate = true
            button.image = glyph
            button.appearsDisabled = true
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            DispatchQueue.main.async { [weak self] in
                self?.statusItem.menu = nil
            }
        } else {
            openSettings()
        }
    }

    // MARK: - Menu actions

    @objc private func triageNow() {
        ActivityLog.shared.record("Triage Now (manual)", kind: .app)
        isBusy = true
        refreshIcon()
        Task {
            await triage.run(scheduled: false)
            isBusy = false
            refreshIcon()
        }
    }

    @objc private func toggleTriage() {
        let enabled = !settingsStore.triageEnabled
        do {
            try settingsStore.setTriageEnabled(enabled)
            ActivityLog.shared.record("Automatic triage \(enabled ? "enabled" : "paused")", kind: .app)
        } catch {
            ActivityLog.shared.record("Could not update rules file: \(error.localizedDescription)", kind: .error, level: .error)
            Notifier.shared.postErrors(["Could not update rules file: \(error.localizedDescription)"])
        }
        refreshTriageMenuState()
    }

    @objc private func checkForUpdates() {
        ActivityLog.shared.record("Checking for updates (Sparkle)", kind: .app, level: .debug)
        updateChecker.checkForUpdates()
    }

    // MARK: - Triage binding

    private func bindTriage() {
        triage.onRun = { [weak self] run in
            self?.lastRun = run
            self?.hadErrors = !run.errors.isEmpty
            self?.updateDigestMenu(run)
            self?.refreshIcon()
        }
        triage.onFatalError = { [weak self] message in
            self?.hadErrors = true
            self?.refreshIcon()
            Task { @MainActor in Notifier.shared.postErrors([message]) }
        }
    }

    private func updateDigestMenu(_ run: TriageRun) {
        var parts: [String] = []
        for (cat, count) in run.byCategory.sorted(by: { $0.value > $1.value }) {
            parts.append("\(count)× \(cat)")
        }
        if run.forwarded > 0 { parts.append("\(run.forwarded)→Silo") }
        if !run.errors.isEmpty { parts.append("\(run.errors.count) errors") }
        let summary = parts.isEmpty ? "nothing new" : parts.joined(separator: " · ")
        digestItem.title = "Last run: \(summary)"
    }

    private func refreshTriageMenuState() {
        settingsStore.refreshFromRules()
        let enabled = settingsStore.triageEnabled
        let dryRun = settingsStore.isDryRun

        enableTriageItem.title = "Automatic Triage"
        enableTriageItem.state = enabled ? .on : .off

        triageNowItem.title = dryRun ? "Triage Now (Dry Run)" : "Triage Now"
        dryRunStatusItem.isHidden = !dryRun

        if let rules = RulesStore.shared.load() {
            Notifier.shared.setQuietHours(rules.polling.quietHours)
        }
        refreshIcon()
    }

    // MARK: - Icon

    private func refreshIcon() {
        let enabled = settingsStore.triageEnabled
        if isBusy {
            iconState = .busy
        } else if hadErrors {
            iconState = .error
        } else if lastRun != nil {
            iconState = .digest
        } else if enabled {
            iconState = .idle
        } else {
            iconState = .disabled
        }
    }

    private func applyIconState(_ state: IconState) {
        guard let button = statusItem.button else { return }
        let image: NSImage?
        switch state {
        case .disabled, .idle, .digest:
            image = MenuBarGlyph.image()
        case .busy:
            image = NSImage(systemSymbolName: "hourglass", accessibilityDescription: "Postmark")
        case .error:
            image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Postmark")
        }
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = state == .disabled
        button.contentTintColor = nil
    }

    // MARK: - Poll loop

    private func observeTriageSettingChanges() {
        NotificationCenter.default.addObserver(
            forName: SettingsStore.triageSettingDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshTriageMenuState()
                self.schedulePoll()
            }
        }
    }

    private func schedulePoll() {
        pollTimer?.invalidate()
        pollTimer = nil

        // Automatic triage off: no scheduled runs at all. Only manual "Triage Now"
        // runs when paused. The MailKit signal path is gated the same way in TriageTrigger.
        guard settingsStore.triageEnabled else {
            ActivityLog.shared.record("Automatic triage paused — no scheduled runs", kind: .app, level: .debug)
            return
        }

        let interval = TimeInterval(max(settingsStore.pollingIntervalMinutes, 1) * 60)
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isBusy = true
                self.refreshIcon()
                await self.triage.run(scheduled: true)
                self.isBusy = false
                self.refreshIcon()
            }
        }
        ActivityLog.shared.record("Scheduled triage to poll every \(settingsStore.pollingIntervalMinutes) min", kind: .app, level: .debug)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    // MARK: - Updates

    private func observeUpdateState() {
        canCheckUpdatesCancellable = updateChecker.$canCheckForUpdates
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canCheck in
                self?.checkUpdatesItem.isEnabled = canCheck
            }
    }

    // MARK: - Settings window

    #if DEBUG
    /// Dev-only: empty the SQLite cooldown/analysis database.
    @objc private func clearAnalysis() {
        RulesStore.shared.clearAnalysis()
    }
    #endif

    @objc private func openSettings() {
        if let window = settingsWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = SettingsView()
            .environmentObject(settingsStore)
            .environmentObject(updateChecker)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Postmark"
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.contentMinSize = NSSize(width: 740, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
        ActivityLog.shared.record("Settings window opened", kind: .app, level: .debug)
    }

    // MARK: - Activity window

    @objc private func openActivity() {
        if let window = activityWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = ActivityWindowView(log: ActivityLog.shared)
            .environmentObject(settingsStore)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Postmark Activity"
        window.contentView = NSHostingView(rootView: rootView)
        window.center()
        window.contentMinSize = NSSize(width: 640, height: 360)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        activityWindow = window
        ActivityLog.shared.record("Activity window opened", kind: .app, level: .debug)
    }
}

// MARK: - NSWindowDelegate

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        Task { @MainActor in
            switch window {
            case settingsWindow:
                ActivityLog.shared.record("Settings window closed", kind: .app, level: .debug)
                settingsWindow = nil
            case activityWindow:
                ActivityLog.shared.record("Activity window closed", kind: .app, level: .debug)
                activityWindow = nil
            default:
                break
            }
        }
    }
}
