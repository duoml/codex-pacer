import Foundation

/// What Pacer reads from ZCode's database: the newest sessions, each one's
/// last finished turn and last prompt, the reply it is writing, the tool it is
/// running, its last model call, and today's totals. Text is bounded; message
/// content is never read, only roles, kinds, finish reasons and numbers.
struct ZCodeStore {
    typealias Failure = LocalSQLiteReader.Failure
    static let sessionLimit = 128
    /// How long a finished turn stays a completion card.
    static let endingLifetime: TimeInterval = 24 * 3600
    /// Prompts, replies and calls older than this are not looked for.
    static let lookback: TimeInterval = 7 * 24 * 3600

    let home: URL
    private let reader: LocalSQLiteReader

    init(home: URL, files: any PlatformFileSystem) {
        self.home = files.resolvedDirectory(home)
        reader = LocalSQLiteReader(files: files)
    }

    var databaseURL: URL { home.appendingPathComponent("db/db.sqlite", isDirectory: false) }

    struct Session: Equatable {
        let id: String
        let title: String?
        let directory: String?
        /// A subagent's own session; its parent's tool call already shows it.
        let child: Bool
        let updated: Date
    }
    struct Turn: Equatable {
        let id: String
        let status: String
        let started: Date
        let completed: Date
    }
    struct Call: Equatable {
        let model: String?
        let variant: String?
        let outputTokens: Int
        let reasoningTokens: Int
        let started: Date
        let firstToken: Date?
        let completed: Date
    }
    struct Reply: Equatable {
        let created: Date
        /// nil while the model is still writing.
        let finish: String?
    }
    struct Tool: Equatable {
        let name: String
        let started: Date
    }
    struct Today: Equatable {
        var input = 0, output = 0, reasoning = 0
        /// ZCode's own estimate from model prices, not the relay's bill.
        var estimatedCost: Double?
    }

    struct Reading: Equatable {
        var sessions: [Session] = []
        var lastTurn: [String: Turn] = [:]
        var lastPrompt: [String: Date] = [:]
        var lastCall: [String: Call] = [:]
        var latestReply: [String: Reply] = [:]
        var runningTools: [String: [Tool]] = [:]
        var today = Today()
    }

    private static let recent = """
        WITH recent AS (SELECT id FROM session WHERE time_deleted IS NULL AND time_archived IS NULL ORDER BY time_updated DESC LIMIT \(sessionLimit))
        """
    private static let columns: [String: [String]] = [
        "session": ["id", "title", "directory", "task_type", "time_deleted", "time_archived", "time_updated"],
        "turn_usage": ["session_id", "turn_id", "status", "started_at", "completed_at"],
        "message": ["session_id", "time_created", "data"],
        "tool_usage": ["session_id", "tool_name", "status", "started_at"],
        "model_usage": ["session_id", "query_source", "status", "model_id", "variant", "output_tokens", "reasoning_tokens",
                        "started_at", "first_token_at", "completed_at", "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
    ]

    func reading(now: Date) throws -> Reading {
        try reader.snapshot(databaseURL) { db in
            try LocalSQLiteReader.requireTables(Array(Self.columns.keys).sorted(), db: db)
            try requireColumns(db: db)
            var value = Reading()
            value.sessions = try LocalSQLiteReader.query(db, """
                SELECT id, title, directory, task_type, time_updated FROM session
                WHERE time_deleted IS NULL AND time_archived IS NULL ORDER BY time_updated DESC LIMIT \(Self.sessionLimit)
                """) { statement in
                guard let id = Self.identifier(LocalSQLiteReader.text(statement, 0)), let updated = Self.date(LocalSQLiteReader.integer(statement, 4)) else { return nil }
                return Session(id: id, title: Self.title(LocalSQLiteReader.text(statement, 1, limit: 960)),
                               directory: LocalSQLiteReader.text(statement, 2, limit: 1024),
                               child: LocalSQLiteReader.text(statement, 3, limit: 32) == "subagent_child", updated: updated)
            }
            let cutoff = Self.milliseconds(now.addingTimeInterval(-Self.lookback))
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT t.session_id, t.turn_id, t.status, t.started_at, t.completed_at FROM turn_usage t JOIN recent r ON r.id = t.session_id
                WHERE t.started_at > ? GROUP BY t.session_id HAVING max(t.started_at)
                """), bind: [.integer(cutoff)], { statement -> (String, Turn)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let id = Self.identifier(LocalSQLiteReader.text(statement, 1, limit: 128)),
                      let status = LocalSQLiteReader.text(statement, 2, limit: 32), let started = Self.date(LocalSQLiteReader.integer(statement, 3)),
                      let completed = Self.date(LocalSQLiteReader.integer(statement, 4)) else { return nil }
                return (session, Turn(id: id, status: status, started: started, completed: completed))
            }) { value.lastTurn[statement.0] = statement.1 }
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT m.session_id, max(m.time_created) FROM message m JOIN recent r ON r.id = m.session_id
                WHERE m.time_created > ? AND json_extract(m.data, '$.role') = 'user' AND json_extract(m.data, '$.semantics.kind') = 'user_prompt'
                GROUP BY m.session_id
                """), bind: [.integer(cutoff)], { statement -> (String, Date)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let at = Self.date(LocalSQLiteReader.integer(statement, 1)) else { return nil }
                return (session, at)
            }) { value.lastPrompt[statement.0] = statement.1 }
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT m.session_id, max(m.time_created), json_extract(m.data, '$.finish') FROM message m JOIN recent r ON r.id = m.session_id
                WHERE m.time_created > ? AND json_extract(m.data, '$.role') = 'assistant' GROUP BY m.session_id
                """), bind: [.integer(cutoff)], { statement -> (String, Reply)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let created = Self.date(LocalSQLiteReader.integer(statement, 1)) else { return nil }
                let finish = LocalSQLiteReader.text(statement, 2, limit: 32)
                return (session, Reply(created: created, finish: finish?.isEmpty == false ? finish : nil))
            }) { value.latestReply[statement.0] = statement.1 }
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT u.session_id, u.tool_name, u.started_at FROM tool_usage u JOIN recent r ON r.id = u.session_id
                WHERE u.status = 'running' ORDER BY u.started_at DESC LIMIT 64
                """), { statement -> (String, Tool)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let name = LocalSQLiteReader.text(statement, 1, limit: 64),
                      let started = Self.date(LocalSQLiteReader.integer(statement, 2)) else { return nil }
                return (session, Tool(name: name, started: started))
            }) { value.runningTools[statement.0, default: []].append(statement.1) }
            for statement in try LocalSQLiteReader.query(db, (Self.recent + """
                SELECT u.session_id, max(u.started_at), u.model_id, u.variant, u.output_tokens, u.reasoning_tokens, u.started_at, u.first_token_at, u.completed_at
                FROM model_usage u JOIN recent r ON r.id = u.session_id
                WHERE u.query_source = 'main_turn' AND u.status = 'completed' GROUP BY u.session_id
                """), { statement -> (String, Call)? in
                guard let session = Self.identifier(LocalSQLiteReader.text(statement, 0)), let started = Self.date(LocalSQLiteReader.integer(statement, 6)),
                      let completed = Self.date(LocalSQLiteReader.integer(statement, 8)) else { return nil }
                let output = Int(clamping: LocalSQLiteReader.integer(statement, 4) ?? 0), reasoning = Int(clamping: LocalSQLiteReader.integer(statement, 5) ?? 0)
                return (session, Call(model: Self.identifier(LocalSQLiteReader.text(statement, 2, limit: 64), allowSlashDot: true),
                                      variant: LocalSQLiteReader.text(statement, 3, limit: 32),
                                      outputTokens: output, reasoningTokens: reasoning, started: started,
                                      firstToken: Self.date(LocalSQLiteReader.integer(statement, 7)), completed: completed))
            }) { value.lastCall[statement.0] = statement.1 }
            let day = Self.milliseconds(Calendar.current.startOfDay(for: now))
            for statement in try LocalSQLiteReader.query(db, """
                SELECT coalesce(sum(input_tokens + cache_read_input_tokens + cache_creation_input_tokens), 0), coalesce(sum(output_tokens), 0), coalesce(sum(reasoning_tokens), 0)
                FROM model_usage WHERE started_at >= ? AND status = 'completed'
                """, bind: [.integer(day)], { statement -> Today? in
                guard let input = LocalSQLiteReader.integer(statement, 0), let output = LocalSQLiteReader.integer(statement, 1),
                      let reasoning = LocalSQLiteReader.integer(statement, 2) else { return nil }
                return Today(input: Int(clamping: input), output: Int(clamping: output), reasoning: Int(clamping: reasoning))
            }) { value.today = statement }
            let costs = try LocalSQLiteReader.query(db, """
                SELECT sum(json_extract(data, '$.cost')) FROM message
                WHERE time_created >= ? AND json_extract(data, '$.role') = 'assistant'
                """, bind: [.integer(day)]) { LocalSQLiteReader.real($0, 0) }
            value.today.estimatedCost = costs.first.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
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

    /// Session and turn ids are opaque tokens; anything with structure is not passed on.
    private static func identifier(_ value: String?, allowSlashDot: Bool = false) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(trimmed.utf8.count),
              trimmed.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0) || (allowSlashDot && "/.".unicodeScalars.contains($0)) }) else { return nil }
        return trimmed
    }
    private static func title(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(240))
    }
    /// Milliseconds since the epoch, as ZCode stores them.
    static func date(_ value: Int64?) -> Date? {
        guard let value, (1_000_000_000_000..<10_000_000_000_000).contains(value) else { return nil }
        return Date(timeIntervalSince1970: Double(value) / 1000)
    }
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
