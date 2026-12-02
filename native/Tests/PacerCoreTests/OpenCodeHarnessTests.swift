import Foundation
import SQLite3
import XCTest
@testable import PacerCore

final class OpenCodeHarnessTests: XCTestCase {
    private struct NoEvents: ActivityFileEvents {
        func watch(_ url: URL, isDirectory: Bool,
                   changed: @escaping @Sendable (ActivityFileEvent) -> Void) -> (any ActivityFileWatch)? { nil }
    }
    private actor Updates {
        var history: [HarnessActivity] = []
        func append(_ value: HarnessActivity) { history.append(value) }
    }
    private final class Clock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
        func advance(_ seconds: TimeInterval) { date.addTimeInterval(seconds) }
        var ms: Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    }

    private let at = Date(timeIntervalSince1970: 1_800_000_000)
    private var ms: Int64 { OpenCodeStore.milliseconds(at) }
    private let session = "ses_11111111-1111-4111-8111-111111111111"
    private let helper = "ses_22222222-2222-4222-8222-222222222222"

    private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        private let session = "ses_11111111-1111-4111-8111-111111111111"
        private let ms: Int64 = 1_800_000_000_000
        private var db: OpaquePointer?
        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let url = home.appendingPathComponent("opencode.db")
            guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            try exec("PRAGMA journal_mode=WAL")
            try exec("""
                CREATE TABLE session_v2(id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT, title TEXT, agent TEXT, model TEXT,
                    time_created INTEGER, time_updated INTEGER, time_busy INTEGER, time_idle INTEGER, time_archived INTEGER, idle_outcome TEXT);
                CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT);
                CREATE TABLE session_part(message_id TEXT, session_id TEXT, ordinal INTEGER, type TEXT, call_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
                """)
        }
        deinit {
            if let db { sqlite3_close(db) }
            try? FileManager.default.removeItem(at: home)
        }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        func session(_ id: String, title: String?, agent: String?, busy: Int64?, idle: Int64?, updated: Int64? = nil) throws {
            try exec("""
                INSERT INTO session_v2(id, title, agent, directory, model, time_created, time_updated, time_busy, time_idle) VALUES
                ('\(id)', \(title.map { "'\($0)'" } ?? "NULL"), \(agent.map { "'\($0)'" } ?? "NULL"), '/work/project', '{"id":"GLM-5.4","providerID":"csi-provider","variant":"high"}',
                \(updated ?? ms), \(updated ?? ms), \(busy.map(String.init) ?? "NULL"), \(idle.map(String.init) ?? "NULL"))
                """)
        }
        func setBusy(_ busy: Int64?, idle: Int64?) throws {
            try exec("UPDATE session_v2 SET time_busy=\(busy.map(String.init) ?? "NULL"), time_idle=\(idle.map(String.init) ?? "NULL"), time_updated=\(max(busy ?? 0, idle ?? 0)) WHERE id='\(session)'")
        }
        func message(_ id: String, type: String, at: Int64, data: String) throws {
            try exec("INSERT INTO session_message(id, session_id, type, seq, time_created, time_updated, data) VALUES ('\(id)', '\(session)', '\(type)', 0, \(at), \(at), '\(data)')")
        }
        func tool(_ id: String, name: String, status: String, at: Int64) throws {
            try exec("INSERT INTO session_part(message_id, session_id, ordinal, type, call_id, time_created, time_updated, data) VALUES ('m', '\(session)', 0, 'tool', '\(id)', \(at), \(at), '{\"type\":\"tool\",\"id\":\"\(id)\",\"name\":\"\(name)\",\"state\":{\"status\":\"\(status)\"}}')")
        }
        func closeTool(_ id: String) throws {
            try exec("UPDATE session_part SET data = replace(replace(data, '\"pending\"', '\"completed\"'), '\"running\"', '\"completed\"') WHERE call_id='\(id)'")
        }
    }

    /// The host's answer about where opencode runs, changed by a test as it goes.
    private actor Probe {
        var answer = LocalSessionProcess(presence: .background)
        func set(_ value: LocalSessionProcess) { answer = value }
    }

    private func monitor(_ clock: Clock, process: (@Sendable (String, String?) async -> LocalSessionProcess)? = nil) throws -> any LocalHarnessMonitor {
        var modules = LocalHarnessMonitors(platform: .macOS, io: .init(files: TestFileSystem(), events: NoEvents(), now: { clock.date }, sessionProcess: process))
        let definition = try XCTUnwrap(modules.definition(for: .opencode))
        return modules.monitor(for: definition)
    }

    private func latest(_ updates: Updates) async throws -> HarnessActivity {
        let history = await updates.history
        return try XCTUnwrap(history.last)
    }
    private func task(_ updates: Updates) async throws -> SessionActivity {
        let observation = try await latest(updates)
        XCTAssertEqual(observation.activities.count, 1, "A subagent's own session stays out of the list")
        return try XCTUnwrap(observation.activities.first)
    }

    func testABusySessionFollowsItsToolsAndRepliesThenItsOutcome() async throws {
        let fixture = try Fixture(), clock = Clock(at), monitor = try monitor(clock), updates = Updates()
        try fixture.session(session, title: "Fix the flaky test", agent: nil, busy: ms - 1_000, idle: ms - 5_000)
        try fixture.session(helper, title: "rg", agent: "rg", busy: ms, idle: nil)
        try fixture.message("m-user", type: "user", at: ms - 1_000, data: "{\"time\":{\"created\":\(ms - 1_000)}}")
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        var activity = try await task(updates)
        let id = activity.id
        let first = try await latest(updates)
        XCTAssertEqual(first.status, .ready)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .thinking)
        XCTAssertEqual(activity.title, "Fix the flaky test"); XCTAssertEqual(activity.project, "project")
        XCTAssertEqual(activity.modelName, "GLM-5.4"); XCTAssertEqual(activity.reasoningEffort, "high")

        // A tool that runs is the current step.
        try fixture.tool("call-1", name: "bash", status: "running", at: clock.ms)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .tool)

        // A tool left pending is a permission prompt once it has waited.
        try fixture.closeTool("call-1")
        try fixture.tool("call-2", name: "edit", status: "pending", at: clock.ms)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .tool, "A tool that just appeared may still be starting")
        clock.advance(6)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .waitingForInput); XCTAssertTrue(activity.waitingForApproval)
        var observation = try await latest(updates)
        XCTAssertEqual(observation.requests.map(\.kind), [.approval])

        // While the model is still writing, a pending tool is only receiving its arguments.
        try fixture.closeTool("call-2")
        try fixture.tool("call-4", name: "write", status: "pending", at: clock.ms)
        try fixture.message("m-writing", type: "assistant", at: clock.ms,
                            data: "{\"time\":{\"created\":\(clock.ms)},\"model\":{\"id\":\"GLM-5.4\",\"providerID\":\"csi-provider\"},\"tokens\":{\"input\":10,\"output\":0}}")
        clock.advance(20)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .thinking, "Arguments still streaming: no prompt")
        observation = try await latest(updates)
        XCTAssertTrue(observation.requests.isEmpty)
        try fixture.closeTool("call-4")
        try fixture.exec("DELETE FROM session_message WHERE id='m-writing'")

        // A question is a reply the user owes.
        try fixture.closeTool("call-2")
        try fixture.tool("call-3", name: "question", status: "pending", at: clock.ms)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .waitingForInput); XCTAssertFalse(activity.waitingForApproval)
        observation = try await latest(updates)
        XCTAssertEqual(observation.requests.map(\.kind), [.input])

        // The model writing a reply is work again.
        try fixture.closeTool("call-3")
        try fixture.message("m-reply", type: "assistant", at: clock.ms,
                            data: "{\"time\":{\"created\":\(clock.ms)},\"model\":{\"id\":\"GLM-5.4\",\"providerID\":\"csi-provider\"},\"tokens\":{\"input\":10,\"output\":0}}")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .thinking)

        // A quiet stretch while the turn is busy (the next request has not started yet, or a slow
        // model is starting) is not a prompt: no request appears however long it lasts.
        clock.advance(10)
        let done = clock.ms
        try fixture.message("m-reply-done", type: "assistant", at: done,
                            data: "{\"time\":{\"created\":\(done - 10_000),\"completed\":\(done),\"firstToken\":\(done - 9_000)},\"tokens\":{\"input\":10,\"output\":500,\"reasoning\":100}}")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running); XCTAssertEqual(activity.stage, .thinking)
        observation = try await latest(updates)
        XCTAssertTrue(observation.requests.isEmpty, "A finished reply with nothing open is still a working turn")
        clock.advance(60)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .running, "A minute of silence in a busy turn is not an approval prompt")
        observation = try await latest(updates)
        XCTAssertTrue(observation.requests.isEmpty)

        // The turn ends with an idle message that names its outcome.
        clock.advance(10)
        let ended = clock.ms
        try fixture.message("m-idle", type: "idle", at: ended, data: "{\"time\":{\"created\":\(ended)},\"outcome\":\"succeeded\"}")
        try fixture.setBusy(ms - 1_000, idle: ended)
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .completed); XCTAssertEqual(activity.id, id)
        XCTAssertTrue(activity.hasLiveEvidence, "Pacer saw this turn work, so its ending is news")
        XCTAssertEqual(activity.responsePerformance?.tokensPerSecond ?? 0, 55.6, accuracy: 0.5, "A finished task keeps its last response's rate: 500 output tokens over nine seconds")

        try fixture.exec("UPDATE session_message SET data = replace(data, 'succeeded', 'failed') WHERE id='m-idle'")
        await monitor.refresh()
        activity = try await task(updates)
        XCTAssertEqual(activity.phase, .interrupted); XCTAssertTrue(activity.turnFailed)

        await monitor.stop()
        let before = await updates.history.count
        try fixture.exec("DELETE FROM session_v2")
        await monitor.refresh()
        let after = await updates.history.count
        XCTAssertEqual(after, before, "A stopped monitor publishes nothing")
    }

    /// A run that another program keeps in the background has no window to show. It is a
    /// task only while a terminal runs opencode, and its ending is news only for a run
    /// Pacer showed working.
    func testASessionWithoutATerminalBehindItIsNotATask() async throws {
        let fixture = try Fixture(), clock = Clock(at), updates = Updates(), probe = Probe()
        let monitor = try monitor(clock, process: { _, _ in await probe.answer })
        try fixture.session(session, title: "Background run", agent: nil, busy: ms - 1_000, idle: nil)
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        var observation = try await latest(updates)
        XCTAssertEqual(observation.status, .ready)
        XCTAssertTrue(observation.activities.isEmpty, "No terminal runs it, so nothing is listed")

        await probe.set(.init(presence: .terminal))
        await monitor.refresh()
        observation = try await latest(updates)
        XCTAssertEqual(observation.activities.map(\.phase), [.running])

        // A folder the host could not match keeps its session while a terminal runs opencode somewhere.
        XCTAssertTrue(OpenCodeMonitor.shows(.init(presence: .absent, terminalElsewhere: true)))
        XCTAssertFalse(OpenCodeMonitor.shows(.init(presence: .absent)), "No terminal anywhere: the record is a background run or a dead one")
        XCTAssertFalse(OpenCodeMonitor.shows(.init(presence: .background, terminalElsewhere: true)))
        XCTAssertTrue(OpenCodeMonitor.shows(.init(presence: .terminal)))
        XCTAssertTrue(OpenCodeMonitor.shows(nil), "Where the host cannot tell, every session is a task")

        // The terminal goes away and the run ends in the background: nothing is announced.
        await probe.set(.init(presence: .background))
        await monitor.refresh()
        var afterHide = try await latest(updates)
        XCTAssertTrue(afterHide.activities.isEmpty)
        clock.advance(10)
        let ended = clock.ms
        try fixture.message("m-idle", type: "idle", at: ended, data: "{\"time\":{\"created\":\(ended)},\"outcome\":\"succeeded\"}")
        try fixture.setBusy(ms - 1_000, idle: ended)
        await monitor.refresh()
        afterHide = try await latest(updates)
        XCTAssertTrue(afterHide.activities.isEmpty, "A run Pacer stopped showing has no ending to announce")
        await monitor.stop()
    }

    /// After a relaunch, a run that ended while Pacer was away is not shown as a completion.
    func testAnEndingPacerDidNotSeeWorkingIsNotNews() async throws {
        let fixture = try Fixture(), clock = Clock(at), monitor = try monitor(clock), updates = Updates()
        try fixture.session(session, title: "Earlier run", agent: nil, busy: ms - 60_000, idle: ms - 30_000)
        try fixture.message("m-idle", type: "idle", at: ms - 30_000, data: "{\"time\":{\"created\":\(ms - 30_000)},\"outcome\":\"succeeded\"}")
        await monitor.start(home: fixture.home, policy: .expanded) { await updates.append($0) }
        let observation = try await latest(updates)
        XCTAssertEqual(observation.status, .ready)
        XCTAssertTrue(observation.activities.isEmpty, "A run that ended before Pacer watched is history, not a completion card")
        await monitor.stop()
    }

    func testAMissingOrChangedDatabaseReportsItsState() async throws {
        let fixture = try Fixture(), clock = Clock(at), monitor = try monitor(clock), updates = Updates()
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        await monitor.start(home: empty, policy: .collapsed) { await updates.append($0) }
        var status = await updates.history.last?.status
        XCTAssertEqual(status, .missing)
        try fixture.exec("ALTER TABLE session_v2 RENAME COLUMN time_busy TO busy_at")
        await monitor.start(home: fixture.home, policy: .collapsed) { await updates.append($0) }
        status = await updates.history.last?.status
        XCTAssertEqual(status, .incompatible, "A schema change is reported, not guessed at")
        await monitor.stop()
    }
}
