import Foundation

enum ZCodeHarness {
    static let definition = LocalHarnessDefinition(
        descriptor: .init(id: .zcode, name: "ZCode", symbol: "z.circle",
            brand: .init(dark: .init(0x8FC7FF), light: .init(0x2E6FB0), accentLift: 0.28, accentLuminance: 0.1),
            hasRateDisplay: true),
        platforms: [.macOS], home: ".zcode/cli", dataFile: "db/db.sqlite", windowsExecutables: [],
        macApplicationNames: ["ZCode"], macBundleIdentifiers: ["dev.zcode.app"], macTeamIdentifier: "8A5X4JJ39T",
        makeMonitor: { ZCodeMonitor(io: $0) })
}

/// Follows ZCode's sessions from its own database. ZCode writes a turn's row
/// only when the turn ends, so an open turn is a prompt newer than the last
/// turn; what the turn does meanwhile is the tool it is running and the reply
/// it is writing. A turn with neither, for a few seconds, waits on the user.
actor ZCodeMonitor: LocalHarnessMonitor {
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
    /// When an open turn last had nothing running.
    private var idleSince: [String: Date] = [:]
    private var retry: Task<Void, Never>?
    private var retryAt: Date?
    /// An open turn this long without a tool or a reply waits for the user's go-ahead.
    static let approvalGrace: TimeInterval = 3
    /// The finishes ZCode writes when the model's reply is its last word, with no tool asked for.
    static let finalFinishes: Set<String> = ["stop", "completed"]
    /// A reply counts as still being written for this long after it appears.
    static let streamingLifetime: TimeInterval = 1800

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
        lastObservation = nil; witnessed = []; idleSince = [:]
        return old
    }

    private func refresh(ifCurrent current: UInt64) async {
        guard current == generation else { return }
        await refresh()
    }

    func refresh() async {
        guard let home, let publish, let watcher else { return }
        let current = generation
        let db = home.appendingPathComponent(ZCodeHarness.definition.dataFile)
        let wal = URL(fileURLWithPath: db.path + "-wal", isDirectory: false)
        let base = io.files.metadata(home)?.isDirectory == true ? [home, db, wal] : [home.deletingLastPathComponent()]
        // Keep existing watches during the read; reopening them loses writes in the gap.
        if watchURLs.isEmpty { watcher.update(base, interval: policy.interval) }
        watchURLs = base
        let now = io.now()
        var observation: HarnessActivity
        do {
            let reading = try ZCodeStore(home: home, files: io.files).reading(now: now)
            observation = HarnessActivity(status: .ready)
            project(reading, now: now, into: &observation)
        } catch LocalSQLiteReader.Failure.missing {
            observation = HarnessActivity(status: .missing)
            witnessed = []; idleSince = [:]
        } catch LocalSQLiteReader.Failure.incompatible {
            observation = HarnessActivity(status: .incompatible)
        } catch is CancellationError {
            return
        } catch {
            // A read cut short by the budget, or a file changing under it, keeps the last rows.
            observation = lastObservation ?? HarnessActivity(status: .unavailable)
            observation.status = .unavailable
            for index in observation.activities.indices { observation.activities[index].markSourceUnavailable() }
        }
        guard current == generation else { return }
        if observation != lastObservation {
            lastObservation = observation
            await publish(observation)
        }
    }

    private func project(_ reading: ZCodeStore.Reading, now: Date, into observation: inout HarnessActivity) {
        var currentIDs = Set<String>(), nextRetry: TimeInterval?
        for session in reading.sessions where !session.child {
            let lastTurn = reading.lastTurn[session.id]
            let prompt = reading.lastPrompt[session.id]
            // A prompt half a second after the last turn began means a new turn: a turn's row
            // appears only when the turn ends, and its start can trail the prompt's timestamp a little.
            let open = prompt.map { at in lastTurn.map { at > $0.started.addingTimeInterval(0.5) } ?? true } ?? false
            let turnID: String, started: Date
            if open, let prompt {
                turnID = "prompt:" + String(ZCodeStore.milliseconds(prompt)); started = prompt
            } else if let lastTurn, now.timeIntervalSince(lastTurn.completed) < ZCodeStore.endingLifetime {
                turnID = lastTurn.id; started = lastTurn.started
            } else {
                witnessed.remove(session.id); idleSince[session.id] = nil
                continue
            }
            let key = CompletionDismissalStore.digest(["zcode-session", session.id])
            var task = SessionActivity.observedSession(provider: .zcode, session: key, stage: .thinking, at: session.updated)
            task.applyObservedTitle(session.title, project: session.directory.map { URL(fileURLWithPath: $0).lastPathComponent })
            let turn = CompletionDismissalStore.digest(["zcode-turn", key, turnID])
            let call = reading.lastCall[session.id]
            let model = call?.model, effort = call?.variant
            if open {
                witnessed.insert(session.id)
                let state: SessionActivity.ObservedTurnState, changedAt: Date
                if let tool = reading.runningTools[session.id]?.first {
                    idleSince[session.id] = nil
                    changedAt = tool.started
                    if tool.name == "AskUserQuestion" {
                        state = .waiting(.input)
                        observation.requests.append(Self.request(session: key, turn: turn, kind: .input, at: tool.started))
                    } else { state = .working(.tool) }
                } else if let reply = reading.latestReply[session.id], reply.finish == nil,
                          now.timeIntervalSince(reply.created) < Self.streamingLifetime {
                    idleSince[session.id] = nil
                    state = .working(.thinking); changedAt = reply.created
                } else {
                    let since = idleSince[session.id] ?? now
                    idleSince[session.id] = since
                    let idle = now.timeIntervalSince(since)
                    if idle >= Self.approvalGrace, let reply = reading.latestReply[session.id], Self.turnIsOver(reply) {
                        // The model's last word is complete, or its reply went quiet for good, and nothing runs;
                        // ZCode wrote no row for the turn, which happens when a session closes while finishing.
                        // The turn is over: nothing waits for the user's go-ahead. The idle mark stays,
                        // so a later read finds the turn over at once instead of timing it again.
                        state = reply.finish == nil ? .interrupted(failed: false) : .finished
                        changedAt = reply.created
                    } else {
                        changedAt = since
                        if idle >= Self.approvalGrace {
                            state = .waiting(.approval)
                            observation.requests.append(Self.request(session: key, turn: turn, kind: .approval,
                                                                      at: since.addingTimeInterval(Self.approvalGrace)))
                        } else {
                            state = .working(.thinking)
                            nextRetry = min(nextRetry ?? .infinity, Self.approvalGrace - idle + 0.5)
                        }
                    }
                }
                task.applyObservedTurn(state, id: turn, started: started, at: min(now, changedAt), live: true, model: model, effort: effort)
            } else if let lastTurn {
                let live = witnessed.remove(session.id) != nil
                idleSince[session.id] = nil
                let state: SessionActivity.ObservedTurnState
                switch lastTurn.status {
                case "completed": state = .finished
                case "cancelled": state = .interrupted(failed: false)
                default: state = .interrupted(failed: true)
                }
                task.applyObservedTurn(state, id: turn, started: lastTurn.started, at: min(now, lastTurn.completed),
                                       live: live, model: model, effort: effort)
            }
            if let call, call.completed >= started {
                let response = ResponsePerformance(responseID: nil, turnID: turn, outputTokens: call.outputTokens, reasoningTokens: call.reasoningTokens,
                    startedAt: call.firstToken ?? call.started, completedAt: call.completed, source: .observedRequest)
                let latency = call.firstToken.map { $0.timeIntervalSince(call.started) }.flatMap { $0.isFinite && (0...3600).contains($0) ? $0 : nil }
                if let update = SessionPerformanceUpdate(id: task.id, turnID: turn, response: response, firstTokenLatency: latency,
                                                         firstTokenReportedAt: call.firstToken) {
                    update.apply(to: &task)
                }
            }
            observation.activities.append(task)
            currentIDs.insert(session.id)
        }
        witnessed.formIntersection(currentIDs)
        idleSince = idleSince.filter { currentIDs.contains($0.key) }
        var usage = HarnessUsage(contextUsed: nil, contextCapacity: nil, sessionCredits: nil, measuredAt: now)
        usage.today = HarnessTokenUsage(input: reading.today.input, output: reading.today.output, reasoning: reading.today.reasoning,
                                        estimatedCost: reading.today.estimatedCost)
        observation.usage = usage
        if let nextRetry { scheduleRetry(after: nextRetry) }
    }

    /// Whether a reply that is not being written any more ends the turn. A reply that
    /// asks for a tool does not: until that tool starts, the user may be approving it.
    /// A reply that never finished counts only once it has been quiet past the streaming
    /// lifetime, which is how this reply is reached.
    private nonisolated static func turnIsOver(_ reply: ZCodeStore.Reply) -> Bool {
        reply.finish.map(Self.finalFinishes.contains) ?? true
    }

    private nonisolated static func request(session: String, turn: String, kind: PendingAttentionRequest.Kind, at: Date) -> PendingAttentionRequest {
        PendingAttentionRequest(id: "zcode:" + turn + ":" + kind.rawValue, threadID: session, sourceHostID: nil, sourceName: nil,
                                kind: kind, detectedAt: at, provider: .zcode)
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
