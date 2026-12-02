import Foundation

enum OpenCodeHarness {
    static let definition = LocalHarnessDefinition(
        descriptor: .init(id: .opencode, name: "opencode", symbol: "chevron.left.forwardslash.chevron.right",
            brand: .init(dark: .init(0xB4B4B4), light: .init(0x555555), accentLift: 0.3, accentLuminance: 0.09),
            hasRateDisplay: true),
        platforms: [.macOS], home: ".local/share/opencode", dataFile: "opencode.db", windowsExecutables: [],
        makeMonitor: { OpenCodeMonitor(io: $0) })
}

/// Follows opencode's sessions from its own database. A session works while
/// its busy time is later than its idle time; each turn ends with an idle
/// message that names its outcome. While a turn runs, an open tool part is
/// its current step. A tool left pending after the model finished writing
/// waits for the user's go-ahead; a pending `question` tool waits for a reply.
/// A busy turn with nothing open is still working: opencode sits quiet for
/// many seconds between a reply and the next request, or while a slow model
/// starts, and that silence must never read as a prompt.
/// Only a session that a terminal runs is a task. Another coding agent may
/// start opencode in the background; that session has no window to show and
/// no tab to return to, so it is left out, its ending included. An ending is
/// news only for a turn Pacer showed working.
actor OpenCodeMonitor: LocalHarnessMonitor {
    private let io: LocalHarnessIO
    private var home: URL?
    private var generation: UInt64 = 0
    private var policy = ActivityRefreshPolicy.collapsed
    private var watcher: ActivityLogWatcher?
    private var watchURLs: [URL] = []
    private var publish: (@Sendable (HarnessActivity) async -> Void)?
    private var lastObservation: HarnessActivity?
    /// Sessions Pacer has seen working, so that their ending is news.
    private var witnessed: Set<String> = []
    /// Sessions Pacer showed working, from a terminal; only their endings are listed.
    private var shown: Set<String> = []
    private var retry: Task<Void, Never>?
    private var retryAt: Date?
    /// A tool this long pending after the model finished waits for the user's go-ahead.
    /// While the model is still writing, a pending tool is only receiving its arguments.
    static let pendingGrace: TimeInterval = 5
    /// A reply counts as still being written for this long after it appears.
    static let streamingLifetime: TimeInterval = 1800
    /// The tools opencode answers with the user's reply.
    static let questionTools: Set<String> = ["question", "ask_question", "AskUserQuestion"]
    /// How a session's program is looked up with the host.
    static let executable = "opencode"
    /// The fallback read while nothing works. A write whose event went missing
    /// cannot then leave a task behind for good.
    static let idlePoll: TimeInterval = 60

    init(io: LocalHarnessIO) { self.io = io }

    func start(home: URL, policy: ActivityRefreshPolicy, publish: @escaping @Sendable (HarnessActivity) async -> Void) async {
        _ = reset()
        self.home = home; self.policy = policy; self.publish = publish
        let current = generation
        watcher = ActivityLogWatcher(files: io.files, events: io.events, interval: policy.interval,
                                     maximumDirectoryWatches: 2, fileExtensions: nil) { [weak self] _ in
            Task { await self?.refresh(ifCurrent: current) }
        }
        await refresh()
    }

    func updatePolicy(_ policy: ActivityRefreshPolicy) {
        self.policy = policy
        watcher?.update(watchURLs, interval: policy.interval, flushPending: policy == .expanded)
    }

    func stop() async {
        let old = reset()
        _ = await old?.activeWatchCount()
    }

    private func reset() -> ActivityLogWatcher? {
        generation &+= 1; home = nil; publish = nil
        retry?.cancel(); retry = nil; retryAt = nil
        let old = watcher; old?.stop(); watcher = nil; watchURLs = []
        lastObservation = nil; witnessed = []; shown = []
        return old
    }

    private func refresh(ifCurrent current: UInt64) async {
        guard current == generation else { return }
        await refresh()
    }

    func refresh() async {
        guard let home, let publish, let watcher else { return }
        let current = generation
        let db = home.appendingPathComponent(OpenCodeHarness.definition.dataFile)
        let wal = URL(fileURLWithPath: db.path + "-wal", isDirectory: false)
        let base = io.files.metadata(home)?.isDirectory == true ? [home, db, wal] : [home.deletingLastPathComponent()]
        // Keep existing watches during the read; reopening them loses writes in the gap.
        if watchURLs.isEmpty { watcher.update(base, interval: policy.interval) }
        watchURLs = base
        let now = io.now()
        var observation: HarnessActivity
        var working = false, retry = false
        do {
            let reading = try OpenCodeStore(home: home, files: io.files).reading(now: now)
            let processes = await Self.processes(reading, io: io)
            guard current == generation else { return }
            observation = HarnessActivity(status: .ready)
            working = project(reading, processes: processes, now: now, into: &observation)
        } catch LocalSQLiteReader.Failure.missing {
            observation = HarnessActivity(status: .missing)
            witnessed = []; shown = []
        } catch LocalSQLiteReader.Failure.incompatible {
            observation = HarnessActivity(status: .incompatible)
        } catch is CancellationError {
            return
        } catch {
            // A read cut short by the budget, or a file changing under it, keeps the last rows
            // and is read again shortly.
            retry = true
            observation = lastObservation ?? HarnessActivity(status: .unavailable)
            observation.status = .unavailable
            for index in observation.activities.indices { observation.activities[index].markSourceUnavailable() }
        }
        guard current == generation else { return }
        if observation != lastObservation {
            lastObservation = observation
            await publish(observation)
        }
        // A background session that ends, or a process that appears or goes away,
        // changes nothing on disk; neither does a write whose event went missing.
        watcher.poll(after: working || retry ? policy.interval : Self.idlePoll)
    }

    /// The host's word on every session that works, read once per pass.
    private static func processes(_ reading: OpenCodeStore.Reading, io: LocalHarnessIO) async -> [String: LocalSessionProcess] {
        guard let sessionProcess = io.sessionProcess else { return [:] }
        var result: [String: LocalSessionProcess] = [:]
        for session in reading.sessions where session.primary && session.isBusy {
            result[session.id] = await sessionProcess(executable, session.directory)
        }
        return result
    }

    /// Whether a working session is a task. Without the host's word it always
    /// is. No process in its folder leaves it a task only where a terminal runs
    /// opencode somewhere else, since the host may have failed to match the folder.
    static func shows(_ process: LocalSessionProcess?) -> Bool {
        guard let process else { return true }
        switch process.presence {
        case .terminal: return true
        case .background: return false
        case .absent: return process.terminalElsewhere
        }
    }

    /// Returns whether any primary session works, shown or not.
    private func project(_ reading: OpenCodeStore.Reading, processes: [String: LocalSessionProcess], now: Date,
                         into observation: inout HarnessActivity) -> Bool {
        var currentIDs = Set<String>(), nextRetry: TimeInterval?, working = false
        for session in reading.sessions where session.primary {
            let busy = session.isBusy
            working = working || busy
            let prompt = reading.lastPrompt[session.id], ending = reading.lastEnding[session.id]
            let turnID: String, started: Date
            if busy {
                guard Self.shows(processes[session.id]) else { witnessed.remove(session.id); shown.remove(session.id); continue }
                turnID = "turn:" + String(OpenCodeStore.milliseconds(prompt ?? session.busy ?? session.updated))
                started = prompt ?? session.busy ?? session.updated
            } else if let ending, now.timeIntervalSince(ending.at) < OpenCodeStore.endingLifetime {
                // A turn Pacer never showed working has no ending to announce.
                guard shown.contains(session.id) else { continue }
                turnID = "end:" + String(OpenCodeStore.milliseconds(ending.at)); started = prompt ?? ending.at
            } else {
                witnessed.remove(session.id); shown.remove(session.id)
                continue
            }
            let key = CompletionDismissalStore.digest(["opencode-session", session.id])
            var task = SessionActivity.observedSession(provider: .opencode, session: key, stage: .thinking, at: session.updated)
            task.applyObservedTitle(session.title, project: session.directory.map { URL(fileURLWithPath: $0).lastPathComponent })
            let turn = CompletionDismissalStore.digest(["opencode-turn", key, turnID])
            let reply = reading.latestReply[session.id]
            let model = session.model, effort = session.variant
            if busy {
                witnessed.insert(session.id); shown.insert(session.id)
                let tools = reading.openTools[session.id] ?? []
                // The model writes the tool's arguments first; only a tool still pending after
                // that is finished can be waiting for the user.
                let writing = reply?.completed == nil && reply.map { now.timeIntervalSince($0.created) < Self.streamingLifetime } == true
                let state: SessionActivity.ObservedTurnState, changedAt: Date
                if !writing, let question = tools.first(where: { $0.status == "pending" && Self.questionTools.contains($0.name) }) {
                    state = .waiting(.input); changedAt = question.created
                    observation.requests.append(Self.request(session: key, turn: turn, kind: .input, at: question.created))
                } else if !writing, let pending = tools.first(where: { $0.status == "pending" }) {
                    let waited = now.timeIntervalSince(pending.created)
                    changedAt = pending.created
                    if waited >= Self.pendingGrace {
                        state = .waiting(.approval)
                        observation.requests.append(Self.request(session: key, turn: turn, kind: .approval,
                                                                  at: pending.created.addingTimeInterval(Self.pendingGrace)))
                    } else {
                        state = .working(.tool)
                        nextRetry = min(nextRetry ?? .infinity, Self.pendingGrace - waited + 0.5)
                    }
                } else if tools.contains(where: { $0.status == "running" }) {
                    state = .working(.tool); changedAt = tools[0].created
                } else {
                    state = .working(.thinking); changedAt = reply?.created ?? started
                }
                task.applyObservedTurn(state, id: turn, started: started, at: min(now, changedAt), live: true, model: model, effort: effort)
            } else if let ending {
                // The first read of an ending Pacer watched arrive is the news; later reads only keep it listed.
                let live = witnessed.remove(session.id) != nil
                let state: SessionActivity.ObservedTurnState
                switch ending.outcome {
                case "succeeded": state = .finished
                case "interrupted": state = .interrupted(failed: false)
                default: state = .interrupted(failed: true)
                }
                task.applyObservedTurn(state, id: turn, started: started, at: min(now, ending.at), live: live, model: model, effort: effort)
            }
            if let reply, let completed = reply.completed, completed >= started {
                let response = ResponsePerformance(responseID: nil, turnID: turn, outputTokens: reply.outputTokens, reasoningTokens: reply.reasoningTokens,
                    startedAt: reply.firstToken ?? reply.started, completedAt: completed, source: .observedRequest)
                let latency = reply.firstToken.map { $0.timeIntervalSince(reply.started) }.flatMap { $0.isFinite && (0...3600).contains($0) ? $0 : nil }
                if let update = SessionPerformanceUpdate(id: task.id, turnID: turn, response: response, firstTokenLatency: latency,
                                                         firstTokenReportedAt: reply.firstToken) {
                    update.apply(to: &task)
                }
            }
            observation.activities.append(task)
            currentIDs.insert(session.id)
        }
        witnessed.formIntersection(currentIDs)
        shown.formIntersection(currentIDs)
        if let nextRetry { scheduleRetry(after: nextRetry) }
        return working
    }

    private nonisolated static func request(session: String, turn: String, kind: PendingAttentionRequest.Kind, at: Date) -> PendingAttentionRequest {
        PendingAttentionRequest(id: "opencode:" + turn + ":" + kind.rawValue, threadID: session, sourceHostID: nil, sourceName: nil,
                                kind: kind, detectedAt: at, provider: .opencode)
    }

    /// A turn that may be waiting changes nothing on disk, so the database
    /// watcher stays quiet; a timed read settles it.
    private func scheduleRetry(after interval: TimeInterval) {
        let due = io.now().addingTimeInterval(interval)
        if let retryAt, retryAt <= due, retry != nil { return }
        retry?.cancel(); retryAt = due
        let current = generation
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, interval) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.settle(current: current)
        }
    }

    private func settle(current: UInt64) async {
        retry = nil; retryAt = nil
        guard current == generation else { return }
        await refresh()
    }
}
