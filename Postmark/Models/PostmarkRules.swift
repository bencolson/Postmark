import Foundation

struct PostmarkRules: Codable, Equatable {
    var version: Int
    var polling: PollingConfig
    var provider: ProviderSpec
    var classifier: ClassifierConfig
    var rules: [Rule]
    var fallback: FallbackConfig
    var attachment: AttachmentConfig

    /// When true, triage classifies and logs without applying Mail actions,
    /// forwarding to Silo, or ticking message cooldown. Optional so pre-existing
    /// rule files without the key still decode (defaulting to false).
    var dryRun: Bool? = nil

    var isDryRun: Bool { dryRun ?? false }
}

struct PollingConfig: Codable, Equatable {
    var intervalMinutes: Int
    var daysWindow: Int
    var enabled: Bool
    var quietHours: QuietHours?

    /// When true, triage considers read messages too. New installs default to
    /// `true` (template). Optional so pre-existing rule files without the key
    /// still decode — those keep their old unread-only behaviour.
    var includeRead: Bool? = nil

    var includeReadOrDefault: Bool { includeRead ?? false }
}

struct QuietHours: Codable, Equatable {
    var start: String   // "HH:mm"
    var end: String
    /// Optional so pre-existing rule files with `{start, end}` decode as enabled.
    var enabled: Bool? = nil

    var isEnabled: Bool { enabled ?? true }

    /// True when `date` falls inside this quiet-hours window (supports overnight ranges).
    func isActive(at date: Date = Date()) -> Bool {
        guard isEnabled else { return false }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let now = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        guard let s = Self.parseMinutes(start), let e = Self.parseMinutes(end) else { return false }
        if s <= e { return now >= s && now < e }
        return now >= s || now < e
    }

    private static func parseMinutes(_ hhmm: String) -> Int? {
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m) else {
            return nil
        }
        return h * 60 + m
    }
}

struct ClassifierConfig: Codable, Equatable {
    var prompt: String
}

struct Rule: Codable, Identifiable, Equatable {
    var id: String
    var label: String
    var action: Action
}

struct Action: Codable, Equatable {
    var markRead: Bool?
    var move: String?
    var leave: Bool?
    var draftReply: Bool?
    var draftPrompt: String?
    /// Optional per-rule recipient — when set (non-empty), the whole message
    /// (body + every attachment) is forwarded to this address as part of the
    /// rule action. Empty/nil means no forward. Optional so pre-existing rule
    /// files without the key still decode.
    var forwardTo: String? = nil
}

struct FallbackConfig: Codable, Equatable {
    var action: Action
}

struct AttachmentConfig: Codable, Equatable {
    var prompt: String
    var forward: ForwardConfig

    /// Inline-body production docs (an HTML call sheet with no attachment).
    /// Optional so pre-existing rule files without the key still decode —
    /// those get `BodyDocsConfig.default`, which is shadow mode.
    var bodyDocs: BodyDocsConfig? = nil

    var bodyDocsOrDefault: BodyDocsConfig { bodyDocs ?? .default }
}

/// Body-document pass: messages whose *body* is the production doc. A cheap
/// keyword pre-filter decides whether the attachment classifier is asked to
/// judge the body; an eligible verdict forwards the body PDF to Silo.
struct BodyDocsConfig: Codable, Equatable {
    /// "off", "shadow" (classify + log what would be sent, send nothing) or
    /// "live". Unknown values are treated as "off". Live also requires triage
    /// itself to be live (`polling.enabled`).
    var mode: String
    /// Case-insensitive whole-word phrases matched against subject + body.
    var keywords: [String]
    /// Distinct keywords that must appear before the LLM is asked.
    var minKeywordHits: Int

    enum Mode { case off, shadow, live }

    var modeValue: Mode {
        switch mode.lowercased() {
        case "shadow": return .shadow
        case "live": return .live
        default: return .off
        }
    }

    static let `default` = BodyDocsConfig(
        mode: "shadow",
        keywords: [
            "call sheet", "callsheet", "call time", "crew call", "unit call",
            "unit base", "base camp", "movement order", "nearest hospital",
            "nearest a&e", "shoot day", "shooting day", "risk assessment",
            "sunrise", "sunset", "tech recce", "estimated wrap",
        ],
        minKeywordHits: 2
    )
}

struct ForwardConfig: Codable, Equatable {
    var to: String
    var onlyTypes: [String]

    /// When true (default), the original message body is rendered to a PDF
    /// (`message-body.pdf`) and attached to every forward — Silo can only
    /// ingest attachments, so an inline-HTML call sheet needs its body shipped
    /// as one. Optional so pre-existing rule files without the key still
    /// decode — those get the new behaviour via `includeBodyPDFOrDefault`,
    /// which defaults to true.
    var includeBodyPDF: Bool? = nil

    var includeBodyPDFOrDefault: Bool { includeBodyPDF ?? true }

    /// Maximum number of auto-forwarded emails Postmark will send during a single
    /// triage sweep (across Silo attachments, body docs, and per-rule forwards).
    /// Optional so pre-existing rule files decode cleanly (defaulting to 10).
    /// 0 disables automatic forwarding entirely.
    var maxForwardsPerRun: Int? = nil

    /// Maximum number of auto-forwarded emails across any rolling 60 minutes,
    /// persisted across runs and restarts. Bounds what a flood of crafted
    /// emails can push out, since a per-run cap resets every poll.
    /// 0 disables automatic forwarding entirely. Defaults to 30.
    var maxForwardsPerHour: Int? = nil

    var maxForwardsPerRunOrDefault: Int { max(0, maxForwardsPerRun ?? 10) }
    var maxForwardsPerHourOrDefault: Int { max(0, maxForwardsPerHour ?? 30) }
}

/// A single message's triage outcome, for the digest and the analysis store.
struct TriageResult {
    let messageID: String
    let subject: String
    let sender: String      // raw "Name <email>"
    let category: String    // matched rule id, or "fallback"
    let forwarded: [String] // doc categories forwarded to Silo
    let errors: [String]
    let tookAction: Bool    // true if any Mail action was attempted (ticks cooldown)
}

struct TriageRun {
    let started: Date
    let processed: Int
    let byCategory: [String: Int]
    let forwarded: Int
    let skipped: Int
    let errors: [String]
    let results: [TriageResult]
}
