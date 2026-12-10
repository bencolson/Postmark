import Foundation

/// Caps automatic forwards (Silo attachments, Silo body docs, rule forwards)
/// both per triage run and across a rolling hour. The hourly history is
/// persisted so restarting the app doesn't reset it. Only confirmed sends
/// count against either limit.
struct ForwardBudget {
    enum Limit: Equatable {
        case perRun(Int)
        case perHour(Int)

        var description: String {
            switch self {
            case .perRun(let n): return "per-run cap (\(n))"
            case .perHour(let n): return "hourly cap (\(n))"
            }
        }
    }

    static let window: TimeInterval = 3600
    static let defaultsKey = "ForwardBudget.recentSends"

    let perRun: Int
    let perHour: Int
    private(set) var sentThisRun = 0
    /// Send timestamps inside the rolling window, oldest first.
    private(set) var recentSends: [Date]

    init(perRun: Int, perHour: Int, recentSends: [Date], now: Date = Date()) {
        self.perRun = max(0, perRun)
        self.perHour = max(0, perHour)
        self.recentSends = recentSends.filter { now.timeIntervalSince($0) < Self.window }.sorted()
    }

    /// The limit that currently blocks a send, or nil when one is allowed.
    func blockingLimit(now: Date = Date()) -> Limit? {
        if sentThisRun >= perRun { return .perRun(perRun) }
        let inWindow = recentSends.filter { now.timeIntervalSince($0) < Self.window }.count
        if inWindow >= perHour { return .perHour(perHour) }
        return nil
    }

    func canSend(now: Date = Date()) -> Bool { blockingLimit(now: now) == nil }

    mutating func recordSend(now: Date = Date()) {
        sentThisRun += 1
        recentSends = recentSends.filter { now.timeIntervalSince($0) < Self.window } + [now]
    }

    // MARK: - Persistence

    static func loadRecentSends(from defaults: UserDefaults = .standard) -> [Date] {
        (defaults.array(forKey: defaultsKey) as? [Double] ?? []).map(Date.init(timeIntervalSince1970:))
    }

    func saveRecentSends(to defaults: UserDefaults = .standard) {
        defaults.set(recentSends.map(\.timeIntervalSince1970), forKey: Self.defaultsKey)
    }
}
