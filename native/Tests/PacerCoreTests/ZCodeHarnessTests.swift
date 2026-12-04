import Foundation
import SQLite3
import XCTest
@testable import PacerCore

final class ZCodeHarnessTests: XCTestCase {
    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool,
                   changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }
    private actor Updates {
        var history: [HarnessActivity] = []
        func append(_ value: HarnessActivity) { history.append(value) }
    }
    /// The monitor reads the clock through this, so a test can let seconds pass.
    private final class Clock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
        func advance(_ seconds: TimeInterval) { date.addTimeInterval(seconds) }
        var ms: Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    }

    private let at = Date(timeIntervalSince1970: 1_800_000_000)
    private var ms: Int64 { ZCodeStore.milliseconds(at) }
    private let session = "sess_11111111-1111-4111-8111-111111111111"
    private let child = "sess_22222222-2222-4222-8222-222222222222"
    private let old = "sess_33333333-3333-4333-8333-333333333333"

    private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        private var db: OpaquePointer?
        init() throws {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("db"), withIntermediateDirectories: true)
            let url = home.appendingPathComponent("db/db.sqlite")
            guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            try exec("PRAGMA journal_mode=WAL")
            try exec("""
                CREATE TABLE session(id TEXT PRIMARY KEY, project_id TEXT, workspace_id TEXT, parent_id TEXT, directory TEXT, title TEXT,
                    task_type TEXT, time_created INTEGER, time_updated INTEGER, time_compacting INTEGER, time_archived INTEGER,
                    time_deleted INTEGER, last_outcome TEXT);
                CREATE TABLE turn_usage(session_id TEXT, turn_id TEXT, status TEXT, started_at INTEGER, completed_at INTEGER,
                    cancelled_by_user INTEGER, error_type TEXT);
                CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
                CREATE TABLE tool_usage(id TEXT PRIMARY KEY, session_id TEXT, turn_id TEXT, tool_name TEXT, approval_status TEXT,
                    status TEXT, started_at INTEGER, completed_at INTEGER);
                CREATE TABLE model_usage(id TEXT PRIMARY KEY, session_id TEXT, turn_id TEXT, query_source TEXT, model_id TEXT, variant TEXT,
                    status TEXT, started_at INTEGER, first_token_at INTEGER, completed_at INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
                    input_tokens INTEGER, cache_read_input_tokens INTEGER, cache_creation_input_tokens INTEGER);
                """)
        }
        deinit {
            if let db { sqlite3_close(db) }
            try? FileManager.default.removeItem(at: home)
        }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        func session(_ id: String, title: String?, type: String = "interactive", directory: String? = "/work/project", updated: Int64) throws {
            try exec("INSERT INTO session(id, title, task_type, directory, time_created, time_updated) VALUES ('\(id)', \(title.map { "'\($0)'" } ?? "NULL"), '\(type)', \(directory.map { "'\($0)'" } ?? "NULL"), \(updated - 60_000), \(updated))")
        }
        /// A message's metadata, as ZCode stores it; no message text is involved.
        func message(_ id: String, session: String, role: String, kind: String?, finish: String?, at: Int64, extra: String = "") throws {
            var data = "{\"role\":\"\(role)\",\"time\":{\"created\":\(at)}\(finish.map { ",\"finish\":\"\($0)\"" } ?? "")\(extra)"
            if let kind { data += ",\"semantics\":{\"kind\":\"\(kind)\"}" }
            data += "}"
            try exec("INSERT INTO message(id, session_id, time_created, time_updated, data) VALUES ('\(id)', '\(session)', \(at), \(at), '\(data)')")
        }
    }

    private func monitor(_ clock: Clock) throws -> any LocalHarnessMonitor {
        var modules = LocalHarnessMonitors(platform: .macOS, io: .init(files: TestFileSystem(), events: NoEvents(), now: { clock.date }))
        let definition = try XCTUnwrap(modules.definition(for: .zcode))
        return modules.monitor(for: definition)
    }

    private func latest(_ updates: Updates) async throws -> HarnessActivity {
        let history = await updates.history
        return try XCTUnwrap(history.last)
    }

    /// The one task in the latest observation.
    private func task(_ updates: Updates) async throws -> SessionActivity {
        let observation = try await latest(updates)
        XCTAssertEqual(observation.activities.count, 1)
        return try XCTUnwrap(observation.activities.first)
    }

    func testAnOpenTurnFollowsItsToolsAndRepliesThenItsEnding() async throws {
        let fixture = try Fixture(), clock = Clock(at), monitor = try monitor(clock), updates = Updates()
        try fixture.session(session, title: "  Fix the flaky test  ", updated: ms)
        try fixture.session(child, title: "child work", type: "subagent_child", updated: ms)
        try fixture.session(old, title: "old work", updated: ms - 3 * 86_400_000)
        // A prompt newer than any turn row: the turn is open, and nothing runs yet.
        try fixture.message("m-prompt", session: session, role: "user", kind: "user_prompt", finish: nil, at: ms - 1_000)
        try fixture.message("m-old-prompt", session: old, role: "user", kind: "system_reminder", finish: nil, at: ms - 3 * 86_400_000)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        var activity = try await task(updates)
        let id = activity.id
        let first = try await latest(updates)
        XCTAssertEqual(first.status, .ready)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .thinking)
        XCTAssertEqual(activity.title, "Fix the flaky test"); XCTAssertEqual(activity.project, "project")
        XCTAssertFalse(id.contains(session), "The session id is not the activity id")

        // Nothing happens for a while: the turn waits on the user.
        clock.advance(4)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .waitingForInput); XCTAssertTrue(activity.waitingForApproval)
        var observation = try await latest(updates)
        XCTAssertEqual(observation.requests.map(\.kind), [.approval])

        // A tool running is the current step.
        try fixture.exec("INSERT INTO tool_usage VALUES ('t1', '\(session)', 'turn', 'Bash', 'none', 'running', \(clock.ms), NULL)")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .tool)
        observation = try await latest(updates)
        XCTAssertTrue(observation.requests.isEmpty)

        // A question is a reply the user owes.
        try fixture.exec("UPDATE tool_usage SET status='completed', completed_at=\(clock.ms) WHERE id='t1'")
        try fixture.exec("INSERT INTO tool_usage VALUES ('t2', '\(session)', 'turn', 'AskUserQuestion', 'none', 'running', \(clock.ms), NULL)")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .waitingForInput); XCTAssertFalse(activity.waitingForApproval)
        observation = try await latest(updates)
        XCTAssertEqual(observation.requests.map(\.kind), [.input])

        // The model writing a reply is work again.
        try fixture.exec("UPDATE tool_usage SET status='completed' WHERE id='t2'")
        try fixture.message("m-reply", session: session, role: "assistant", kind: "assistant_response", finish: nil, at: clock.ms,
                            extra: ",\"modelId\":\"GLM-5.4\"")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .thinking)

        // ZCode writes the turn's row only when the turn ends; the turn began just after its prompt.
        try fixture.exec("INSERT INTO turn_usage VALUES ('\(session)', 'turn-1', 'completed', \(ms - 900), \(clock.ms), 0, NULL)")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .completed); XCTAssertEqual(activity.id, id, "The ending stays on the same task")
        XCTAssertTrue(activity.hasLiveEvidence, "Pacer saw this turn work, so its ending is news")

        // A cancelled turn reads as interrupted, not failed.
        try fixture.exec("UPDATE turn_usage SET status='cancelled', cancelled_by_user=1")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .interrupted); XCTAssertFalse(activity.turnFailed)

        await monitor.stop()
        let before = await updates.history.count
        try fixture.exec("DELETE FROM session")
        await monitor.refresh()
        let after = await updates.history.count
        XCTAssertEqual(after, before, "A stopped monitor publishes nothing")
    }

    /// A turn whose last reply is complete asks nothing of the user. When ZCode writes no
    /// row for it, because the session closed while finishing, the turn is over: it must
    /// not wait for a go-ahead the user can never give.
    func testAFinishedReplyWithoutATurnRowEndsTheTurnInsteadOfWaitingForApproval() async throws {
        let fixture = try Fixture(), clock = Clock(at), monitor = try monitor(clock), updates = Updates()
        try fixture.session(session, title: "Quiet ending", updated: ms)
        try fixture.message("m-prompt", session: session, role: "user", kind: "user_prompt", finish: nil, at: ms - 60_000)
        try fixture.message("m-final", session: session, role: "assistant", kind: "assistant_response", finish: "stop", at: ms - 1_000)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        clock.advance(4)
        await monitor.refresh()
        var activity = try await task(updates)
        XCTAssertEqual(activity.phase, .completed); XCTAssertTrue(activity.hasLiveEvidence, "Pacer shows the turn it saw as ended")
        var observation = try await latest(updates)
        XCTAssertTrue(observation.requests.isEmpty, "A complete reply waits for no go-ahead")

        // A reply that went silent half an hour ago with nothing running ended the turn too, as an interruption.
        try fixture.exec("UPDATE message SET data = replace(data, '\"stop\"', 'null') WHERE id='m-final'")
        clock.advance(1800)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .interrupted); XCTAssertFalse(activity.turnFailed)
        observation = try await latest(updates)
        XCTAssertTrue(observation.requests.isEmpty)

        // A reply that asks for a tool nothing has started yet is what the user may be approving.
        try fixture.exec("DELETE FROM message WHERE id='m-final'")
        try fixture.message("m-call", session: session, role: "assistant", kind: "assistant_response", finish: "tool-calls", at: clock.ms)
        clock.advance(4)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .waitingForInput); XCTAssertTrue(activity.waitingForApproval)
        observation = try await latest(updates)
        XCTAssertEqual(observation.requests.map(\.kind), [.approval])
        await monitor.stop()
    }

    func testSpeedAndTodaysUsageComeFromZCodesOwnRecords() async throws {
        let fixture = try Fixture(), clock = Clock(at), monitor = try monitor(clock), updates = Updates()
        try fixture.session(session, title: "measured", updated: ms)
        try fixture.message("m-prompt", session: session, role: "user", kind: "user_prompt", finish: nil, at: ms - 60_000)
        let day = ZCodeStore.milliseconds(Calendar.current.startOfDay(for: at))
        try fixture.exec("""
            INSERT INTO model_usage VALUES
                ('c1', '\(session)', 'turn', 'main_turn', 'GLM-5.4', 'high', 'completed', \(ms - 12_000), \(ms - 11_000), \(ms - 2_000), 500, 100, 1200, 3000, 800),
                ('c2', '\(session)', 'turn', 'session_title', 'GLM-5.4', NULL, 'completed', \(day + 1_000), NULL, \(day + 2_000), 20, 0, 50, 0, 0),
                ('c3', '\(session)', 'turn', 'main_turn', 'GLM-5.4', NULL, 'error', \(day + 3_000), NULL, NULL, 0, 0, 0, 0, 0)
            """)
        try fixture.message("m-cost", session: session, role: "assistant", kind: "assistant_response", finish: "stop", at: day + 2_000, extra: ",\"cost\":0.4231")
        await monitor.start(home: fixture.home, policy: .collapsed) { await updates.append($0) }
        let observation = try await latest(updates)
        let activity = try XCTUnwrap(observation.activities.first)
        XCTAssertEqual(activity.modelName, "GLM-5.4"); XCTAssertEqual(activity.reasoningEffort, "high")
        XCTAssertEqual(activity.responsePerformance?.tokensPerSecond ?? 0, 55.6, accuracy: 0.5, "500 output tokens over the nine seconds after the first one")
        XCTAssertEqual(try XCTUnwrap(activity.tokensPerSecond(at: clock.date)), 55.6, accuracy: 0.5, "A running task shows its last response's rate while fresh")
        let today = try XCTUnwrap(observation.usage?.today)
        XCTAssertEqual(today.input, 5050, "Every completed call of the day counts, titles included, with its cache reads and writes")
        XCTAssertEqual(today.output, 520)
        XCTAssertEqual(today.estimatedCost ?? 0, 0.4231, accuracy: 0.00001)
        await monitor.stop()
    }

    func testMissingAndChangedDatabasesReportTheirState() async throws {
        let fixture = try Fixture(), clock = Clock(at), monitor = try monitor(clock), updates = Updates()
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        await monitor.start(home: empty, policy: .collapsed) { await updates.append($0) }
        var status = await updates.history.last?.status
        XCTAssertEqual(status, .missing)
        try fixture.exec("DROP TABLE turn_usage")
        await monitor.start(home: fixture.home, policy: .collapsed) { await updates.append($0) }
        status = await updates.history.last?.status
        XCTAssertEqual(status, .incompatible, "A schema change is reported, not guessed at")
        await monitor.stop()
    }
}
