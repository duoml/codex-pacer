import Foundation

/// What Pacer reads from opencode's database: the newest sessions with their
/// busy and idle marks, each one's last prompt, last turn end, last reply and
/// the tool parts still open. Text is bounded; message and tool content is
/// never read, only types, states, names and numbers.
struct OpenCodeStore {
    typealias Failure = LocalSQLiteReader.Failure
    static let sessionLimit = 128
    /// How long a finished turn stays a completion card.
    static let endingLifetime: TimeInterval = 24 * 3600
    /// Messages older than this are not looked for.
    static let lookback: TimeInterval = 7 * 24 * 3600
    /// opencode runs a subagent as its own session named for the agent; these are the primaries.
    static let primaryAgents: Set<String> = ["build", "plan"]

    let home: URL
    private let reader: LocalSQLiteReader

    init(home: URL, files: any PlatformFileSystem) {
        self.home = files.resolvedDirectory(home)
        reader = LocalSQLiteReader(files: files)
    }

    var databaseURL: URL { home.appendingPathComponent("opencode.db", isDirectory: false) }

    struct Session: Equatable {
        let id: String
        let title: String?
        let directory: String?
        let primary: Bool
        let updated: Date
        /// When the session last started and stopped working; a busy time after the idle one means it works now.
        let busy: Date?
        let idle: Date?
        let model: String?
        let variant: String?
        /// A busy time after the idle one means the session works now.
        var isBusy: Bool { busy.map { $0 > (idle ?? .distantPast) } ?? false }
    }
    struct Ending: Equatable {
        let at: Date
        let outcome: String
    }
    struct Reply: Equatable {
        let started: Date
        let created: Date
        /// nil while the model is still writing.
        let completed: Date?
        let firstToken: Date?
        let outputTokens: Int
        let reasoningTokens: Int
    }
    struct Tool: Equatable {
        let name: String
        let status: String
        let created: Date
    }
    struct Reading: Equatable {
        var sessions: [Session] = []
        var lastPrompt: [String: Date] = [:]
        var lastEnding: [String: Ending] = [:]
        var latestReply: [String: Reply] = [:]
        var openTools: [String: [Tool]] = [:]
    }

    private static let recent = """
        WITH recent AS (SELECT id FROM session_v2 WHERE time_archived IS NULL ORDER BY time_updated DESC LIMIT \(sessionLimit))
        """
    private static let columns: [String: [String]] = [
        "session_v2": ["id", "title", "directory", "agent", "model", "time_archived", "time_updated", "time_busy", "time_idle"],
        "session_message": ["session_id", "type", "time_created", "data"],
        "session_part": ["session_id", "type", "time_created", "data"]
    ]

    func reading(now: Date) throws -> Reading {
        try reader.snapshot(databaseURL) { db in
            try LocalSQLiteReader.requireTables(["session_v2", "session_message", "session_part"], db: db)
            try requireColumns(db: db)
            var value = Reading()
            value.sessions = try LocalSQLiteReader.query(db, """
                SELECT id, title, directory, agent, model, time_updated, time_busy, time_idle FROM session_v2
                WHERE time_archived IS NULL ORDER BY time_updated DESC LIMIT \(Self.sessionLimit)
                """) { statement in
                guard let id = Self.identifier(LocalSQLiteReader.text(statement, 0)), let updated = Self.date(LocalSQLiteReader.integer(statement, 5)) else { return nil }
                let agent = LocalSQLiteReader.text(statement, 3, limit: 64)
                let model = Self.model(LocalSQLiteReader.text(statement, 4, limit: 512))
                return Session(id: id, title: Self.title(LocalSQLiteReader.text(statement, 1, limit: 960)),
                               directory: LocalSQLiteReader.text(statement, 2, limit: 1024),
                               primary: agent.map { Self.primaryAgents.contains($0) } ?? true,
                               updated: updated, busy: Self.date(LocalSQLiteReader.integer(statement, 6)), idle: Self.date(LocalSQLiteReader.integer(statement, 7)),
                               model: model?.id, variant: model?.variant)
            }
            let cutoff = Self.milliseconds(now.addingTimeInterval(-Self.lookback))
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT m.session_id, max(m.time_created) FROM session_message m JOIN recent r ON r.id = m.session_id
                WHERE m.type = 'user' AND m.time_created > ? GROUP BY m.session_id
                """), bind: [.integer(cutoff)], { statement -> (String, Date)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let at = Self.date(LocalSQLiteReader.integer(statement, 1)) else { return nil }
                return (session, at)
            }) { value.lastPrompt[statement.0] = statement.1 }
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT m.session_id, max(m.time_created), json_extract(m.data, '$.outcome') FROM session_message m JOIN recent r ON r.id = m.session_id
                WHERE m.type = 'idle' AND m.time_created > ? GROUP BY m.session_id
                """), bind: [.integer(cutoff)], { statement -> (String, Ending)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let at = Self.date(LocalSQLiteReader.integer(statement, 1)),
                      let outcome = LocalSQLiteReader.text(statement, 2, limit: 32) else { return nil }
                return (session, Ending(at: at, outcome: outcome))
            }) { value.lastEnding[statement.0] = statement.1 }
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT m.session_id, max(m.time_created), json_extract(m.data, '$.time.created'), json_extract(m.data, '$.time.completed'),
                       json_extract(m.data, '$.time.firstToken'), json_extract(m.data, '$.tokens.output'), json_extract(m.data, '$.tokens.reasoning')
                FROM session_message m JOIN recent r ON r.id = m.session_id
                WHERE m.type = 'assistant' AND m.time_created > ? GROUP BY m.session_id
                """), bind: [.integer(cutoff)], { statement -> (String, Reply)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let created = Self.date(LocalSQLiteReader.integer(statement, 1)),
                      let started = Self.date(LocalSQLiteReader.integer(statement, 2)) else { return nil }
                return (session, Reply(started: started, created: created, completed: Self.date(LocalSQLiteReader.integer(statement, 3)),
                                       firstToken: Self.date(LocalSQLiteReader.integer(statement, 4)),
                                       outputTokens: Int(clamping: LocalSQLiteReader.integer(statement, 5) ?? 0),
                                       reasoningTokens: Int(clamping: LocalSQLiteReader.integer(statement, 6) ?? 0)))
            }) { value.latestReply[statement.0] = statement.1 }
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT p.session_id, json_extract(p.data, '$.name'), json_extract(p.data, '$.state.status'), p.time_created
                FROM session_part p JOIN recent r ON r.id = p.session_id
                WHERE p.type = 'tool' AND json_extract(p.data, '$.state.status') IN ('pending', 'running') ORDER BY p.time_created DESC LIMIT 64
                """), { statement -> (String, Tool)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let name = LocalSQLiteReader.text(statement, 1, limit: 64),
                      let status = LocalSQLiteReader.text(statement, 2, limit: 32), let created = Self.date(LocalSQLiteReader.integer(statement, 3)) else { return nil }
                return (session, Tool(name: name, status: status, created: created))
            }) { value.openTools[statement.0, default: []].append(statement.1) }
            return value
        }
    }

    /// Every column the queries name must exist; a schema change is reported, not guessed at.
    private func requireColumns(db: OpaquePointer) throws {
        for (table, wanted) in Self.columns {
            let present = Set(try LocalSQLiteReader.query(db, "SELECT name FROM pragma_table_info('\(table)')") { LocalSQLiteReader.text($0, 0) })
            guard present.isSuperset(of: wanted) else { throw Failure.incompatible }
        }
    }

    /// The session's model, as opencode stores it: `{"id": "...", "providerID": "...", "variant": "..."}`.
    private static func model(_ text: String?) -> (id: String?, variant: String?)? {
        guard let text, text.utf8.count <= 512, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let id = (object["id"] as? String).flatMap { identifier($0, allowSlashDotColon: true) }
        let variant = (object["variant"] as? String).flatMap { identifier($0) }
        return id == nil && variant == nil ? nil : (id, variant)
    }

    /// Session ids are opaque tokens; anything with structure is not passed on.
    private static func identifier(_ value: String?, allowSlashDotColon: Bool = false) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let extra: Set<Unicode.Scalar> = allowSlashDotColon ? ["/", ".", ":", "-"] : ["-", "_"]
        guard (1...128).contains(trimmed.utf8.count),
              trimmed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || extra.contains($0) }) else { return nil }
        return trimmed
    }
    private static func title(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(240))
    }
    /// Milliseconds since the epoch, as opencode stores them.
    static func date(_ value: Int64?) -> Date? {
        guard let value, (1_000_000_000_000..<10_000_000_000_000).contains(value) else { return nil }
        return Date(timeIntervalSince1970: Double(value) / 1000)
    }
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
