import Foundation

struct MomentumChatMessage: Codable, Identifiable, Equatable {
    let id: String
    let role: String
    let text: String
    let createdAt: String
    let kind: String
}

struct MomentumToolReceipt: Codable, Equatable {
    let name: String
    let status: String
    let observedAt: String
}

struct MomentumChatResponse: Codable {
    let ok: Bool
    let requestId: String
    let configured: Bool
    let messages: [MomentumChatMessage]
    let toolRuns: [MomentumToolReceipt]
    let error: String?

    func validate(for id: String) throws -> Self {
        guard requestId.caseInsensitiveCompare(id) == .orderedSame, messages.count <= 60, toolRuns.count <= 40,
              Set(messages.map(\.id)).count == messages.count,
              messages.allSatisfy({ !$0.id.isEmpty && $0.id.count <= 200 && ["user", "assistant", "notice"].contains($0.role) && ["chat", "proactive", "status"].contains($0.kind) && $0.text.count <= 12_000 && Self.date($0.createdAt) != nil }),
              toolRuns.allSatisfy({ $0.name.count <= 100 && $0.status.count <= 200 && Self.date($0.observedAt) != nil }),
              (error?.count ?? 0) <= 2_000 else { throw MomentumBridgeError.failed }
        return self
    }

    static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}

struct MomentumObservation: Decodable {
    struct Decision: Decodable {
        let mayInitiate: Bool
        let reason: String
        let eventId: String?
    }
    struct Coverage: Decodable, Identifiable {
        let name: String
        let status: String
        var id: String { name }
    }
    struct Snapshot: Decodable {
        struct Foreground: Decodable { let bundleId: String?; let name: String?; let status: String? }
        struct Input: Decodable { let idleSeconds: Double?; let status: String? }
        struct Browser: Decodable { let domain: String?; let status: String?; let matchesForeground: Bool? }
        struct Console: Decodable { let locked: Bool?; let onConsole: Bool?; let status: String? }
        struct Call: Decodable { let status: String? }
        let foreground: Foreground?
        let input: Input?
        let browser: Browser?
        let console: Console?
        let call: Call?
    }
    let ok: Bool
    let observedAt: String?
    let snapshot: Snapshot?
    let decision: Decision?
    let coverage: [Coverage]?
    let error: String?

    var isFresh: Bool {
        guard let value = observedAt, let date = MomentumChatResponse.date(value) else { return false }
        return (-5...45).contains(Date().timeIntervalSince(date))
    }
}
