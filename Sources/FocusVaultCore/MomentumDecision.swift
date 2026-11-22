import Foundation

/// A proposed next action, never authority to mutate a calendar, mailbox or blocker.
public struct MomentumAction: Codable, Equatable {
    public let title: String
    public let reason: String
    public let minutes: Int
    public let sourcePath: String
    public let sourceLine: Int?

    public init(title: String, reason: String, minutes: Int, sourcePath: String, sourceLine: Int? = nil) {
        self.title = title
        self.reason = reason
        self.minutes = minutes
        self.sourcePath = sourcePath
        self.sourceLine = sourceLine
    }
}

public struct MomentumSource: Codable, Equatable {
    public let path: String
    public let line: Int?
    public init(path: String, line: Int? = nil) { self.path = path; self.line = line }
}

public struct MomentumResponse: Codable, Equatable {
    public let ok: Bool
    public let requestId: String?
    public let engine: String?
    public let reasoningMode: String?
    public let action: MomentumAction?
    public let sources: [MomentumSource]?
    public let observedAt: String?
    public let error: String?

    public init(requestId: String, reasoningMode: String, action: MomentumAction, sources: [MomentumSource], observedAt: String) {
        ok = true; self.requestId = requestId; engine = "pi-durable"
        self.reasoningMode = reasoningMode; self.action = action
        self.sources = sources; self.observedAt = observedAt; error = nil
    }

    public var observedDate: Date? {
        guard let observedAt else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: observedAt) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: observedAt)
    }

    public func isFresh(at date: Date = Date()) -> Bool {
        guard let observedDate else { return false }
        let age = date.timeIntervalSince(observedDate)
        return age >= -60 && age <= 30 * 60
    }

    public func validated(expectedRequestID: String? = nil) throws -> MomentumResponse {
        guard ok, engine == "pi-durable", let requestId, UUID(uuidString: requestId) != nil,
              expectedRequestID == nil || requestId.caseInsensitiveCompare(expectedRequestID!) == .orderedSame,
              reasoningMode == "model" || reasoningMode == "source-based",
              let action, !action.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              action.title.count <= 240, action.reason.count <= 600,
              (1...240).contains(action.minutes), action.sourcePath.count <= 1_024,
              action.sourceLine == nil || action.sourceLine! > 0,
              let sources, !sources.isEmpty, sources.count <= 20,
              sources.allSatisfy({ !$0.path.isEmpty && $0.path.count <= 1_024 && ($0.line == nil || $0.line! > 0) }),
              observedDate != nil else {
            throw MomentumDecisionError.invalidResponse
        }
        return self
    }

    /// Only reveal a real note inside the approved vault, never open arbitrary output paths/URLs.
    public func sourceURL(vaultURL: URL) -> URL? {
        guard let action else { return nil }
        let root = vaultURL.resolvingSymlinksInPath().standardizedFileURL
        let candidate: URL
        if action.sourcePath.hasPrefix("/") {
            candidate = URL(fileURLWithPath: action.sourcePath)
        } else {
            candidate = root.appendingPathComponent(action.sourcePath)
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(root.path + "/"), resolved.pathExtension.lowercased() == "md",
              FileManager.default.isReadableFile(atPath: resolved.path),
              (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return resolved
    }
}

public enum MomentumDecisionError: Error, LocalizedError {
    case invalidResponse
    public var errorDescription: String? { "Momentum returned an invalid or mismatched action. Try another check-in." }
}
