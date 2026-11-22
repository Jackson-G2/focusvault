import Foundation

struct MomentumSourceHealth: Decodable {
    struct Tool: Decodable, Identifiable {
        let tool: String
        let status: String
        let summary: String
        let source: String
        let observedAt: String
        let recovery: String?
        let warnings: [String]
        var id: String { tool }
        var title: String {
            ["activity_now": "Current Mac activity", "browser_active_tab": "Browser domain", "activity_window": "Observed timeline",
             "vaulty_productivity": "Vaulty app minutes", "interruption_context": "Interruption policy", "read_context": "Life Doc & conversation context",
             "calendar_context": "Calendar availability"][tool] ?? tool
        }
        var label: String {
            if tool == "vaulty_productivity" && status == "empty" { return "No recent entries" }
            if tool == "browser_active_tab" && status == "partial" && summary.contains("not foreground") { return "Browser not active" }
            return ["ready": "Working", "partial": "Partial", "unavailable": "Needs attention", "empty": "No samples yet", "hold": "Staying quiet", "verified": "Verified"][status] ?? status
        }
    }
    let ok: Bool
    let schemaVersion: Int
    let observedAt: String
    let tools: [Tool]

    func validated() throws -> Self {
        let allowed: Set<String> = ["activity_now", "browser_active_tab", "activity_window", "vaulty_productivity", "interruption_context", "read_context", "calendar_context"]
        guard ok, schemaVersion == 1, tools.count == allowed.count, Set(tools.map(\.tool)) == allowed,
              let timestamp = MomentumChatResponse.date(observedAt), (-5...60).contains(Date().timeIntervalSince(timestamp)),
              tools.allSatisfy({ ["ready", "partial", "unavailable", "empty", "hold", "verified"].contains($0.status)
                  && $0.summary.count <= 500 && $0.source.count <= 300 && ($0.recovery?.count ?? 0) <= 1_000
                  && $0.warnings.count <= 8 && $0.warnings.allSatisfy({ $0.count <= 1_000 }) && MomentumChatResponse.date($0.observedAt) != nil }) else { throw MomentumBridgeError.failed }
        return self
    }
}

struct MomentumPersonalRule: Codable, Equatable {
    let intention: String
    let until: Date
    let youtubeIsDistraction: Bool
    let callFreeUntil: Date?
    var active: Bool { until > Date() && until.timeIntervalSinceNow <= 4 * 3_600 }
}
