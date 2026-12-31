import Foundation
import Security
import SQLite3

enum DictationModel: String, CaseIterable, Identifiable, Codable {
    case cohere = "nativ-community/cohere-transcribe-2.0-4bit"
    case gpt = "gpt-transcribe"
    case mini = "gpt-4o-mini-transcribe"

    var id: Self { self }
    var isLocal: Bool { self == .cohere }
    var title: String {
        switch self {
        case .cohere: return "Cohere Transcribe 2 · 4-bit"
        case .gpt: return "GPT Transcribe"
        case .mini: return "GPT-4o Mini Transcribe"
        }
    }
}

struct DictationEntry: Codable, Identifiable {
    let id: UUID
    let date: Date
    let text: String
    let model: DictationModel?
    let seconds: Double?
    var whisperFlowID: Int64? = nil

    var detail: String {
        let source = model?.title ?? "WhisperFlow"
        let duration = seconds.map { "  ·  \(Int($0.rounded()))s" } ?? ""
        return "\(date.formatted(date: .abbreviated, time: .shortened))  ·  \(source)\(duration)"
    }
}

final class DictationLibrary: ObservableObject {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Vaulty/Dictation", isDirectory: true)
    static let whisperFlowHistory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/whisperflow/audit/review.sqlite3")
    let directory: URL
    @Published private(set) var entries: [DictationEntry] = []
    @Published private(set) var dictionary: [String: String] = [:]
    @Published var error: String?

    init(directory: URL = DictationLibrary.directory) {
        self.directory = directory
        entries = read("history", fallback: [])
        dictionary = read("dictionary", fallback: [:])
    }

    func append(_ text: String, model: DictationModel, seconds: Double) {
        let entry = DictationEntry(id: UUID(), date: Date(), text: text, model: model, seconds: seconds)
        updateHistory { [entry] + $0.prefix(499) }
    }

    func remove(_ id: UUID? = nil) {
        updateHistory { current in
            id.map { target in current.filter { $0.id != target } } ?? []
        }
    }

    /// Called only from the import action. Read final text, leaving the source journal intact.
    func importHistory(from source: URL = DictationLibrary.whisperFlowHistory) -> Int? {
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(source.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        let sql = "SELECT id, pasted, strftime('%s', saved_at) FROM utterances ORDER BY id DESC LIMIT 500"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard opened == SQLITE_OK, sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            error = "Couldn’t open the WhisperFlow journal."
            return nil
        }
        var additions: [DictationEntry] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            let id = sqlite3_column_int64(statement, 0)
            if let bytes = sqlite3_column_text(statement, 1) {
                let text = String(cString: bytes)
                let date = Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
                if !text.isEmpty {
                    additions.append(DictationEntry(id: UUID(), date: date, text: text,
                                                    model: nil, seconds: nil, whisperFlowID: id))
                }
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else {
            error = "Couldn’t finish reading the WhisperFlow journal. Try importing again."
            return nil
        }
        var count = 0
        let saved = updateHistory { current in
            let known = Set(current.compactMap(\.whisperFlowID))
            let fresh = additions.filter { $0.whisperFlowID.map(known.contains) == false }
            let merged = Array((current + fresh).sorted { $0.date > $1.date }.prefix(500))
            count = merged.filter { $0.whisperFlowID.map { !known.contains($0) } == true }.count
            return merged
        }
        return saved ? count : nil
    }

    @discardableResult
    private func updateHistory(_ change: ([DictationEntry]) -> [DictationEntry]) -> Bool {
        guard let next = update("history", fallback: [DictationEntry](), change: change) else { return false }
        entries = next
        return true
    }

    @discardableResult
    func setWord(_ spoken: String, replacement: String?) -> Bool {
        let key = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        let result = update("dictionary", fallback: [String: String]()) { current in
            var next = current.filter { $0.key.caseInsensitiveCompare(key) != .orderedSame }
            next[key] = replacement
            return next
        }
        guard let result else { return false }
        dictionary = result
        return true
    }

    private func read<T: Decodable>(_ name: String, fallback: T) -> T {
        do {
            return try contents(of: directory.appendingPathComponent(name + ".json"), fallback: fallback)
        } catch {
            self.error = "Couldn’t read the saved \(name) on this Mac."
            return fallback
        }
    }

    private func contents<T: Decodable>(of file: URL, fallback: T) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: file))
        } catch let issue as NSError where issue.domain == NSCocoaErrorDomain && issue.code == NSFileReadNoSuchFileError {
            return fallback
        }
    }

    private func update<T: Codable>(_ name: String, fallback: T, change: (T) -> T) -> T? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = directory.appendingPathComponent(name + ".json")
            var issue: NSError?
            var result: T?
            NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &issue) { url in
                do {
                    let value = change(try contents(of: url, fallback: fallback))
                    try JSONEncoder().encode(value).write(to: url, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    result = value
                } catch {
                    self.error = "Couldn’t update the saved \(name) on this Mac."
                }
            }
            if let issue { throw issue }
            return result
        } catch {
            self.error = "Couldn’t save the \(name) on this Mac."
            return nil
        }
    }
}

enum DictationKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.jacksongb.vaulty.dictation",
        kSecAttrAccount as String: "OpenAI"
    ]

    static func read() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        guard status == errSecSuccess, let bytes = item as? Data, let key = String(data: bytes, encoding: .utf8) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Enter your OpenAI API key in Speech to Text settings."
            ])
        }
        return key
    }

    static func save(_ key: String) throws {
        let attributes = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(attributes) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
