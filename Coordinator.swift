import Foundation

// MARK: - Cooperative Signal Cancellation

final class SignalCancellation: CancellationToken {
    private let lock = NSLock()
    private var cancelled = false
    private var sources: [DispatchSourceSignal] = []

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func install() {
        let queue = DispatchQueue(label: "skydive.signal.cancellation")
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in
                self?.trigger()
            }
            source.resume()
            sources.append(source)
        }
    }

    func trigger() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func uninstall() {
        for source in sources {
            source.cancel()
        }
        sources.removeAll()
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
    }
}

final class NeverCancelled: CancellationToken {
    var isCancelled: Bool { false }
}

// MARK: - Task Matching (Pure Logic)

enum TaskMatchResult: Equatable {
    case pending
    case matched(SkydiveTask)
    case ambiguous([Int])
}

enum TaskMatcher {
    static func match(
        candidates: [SkydiveTask],
        sentPrompt: String,
        correlationToken: String?
    ) -> TaskMatchResult {
        let typed = candidates.filter { $0.source == "typed" }
        guard !typed.isEmpty else { return .pending }

        let normalizedPrompt = canonical(sentPrompt)
        let exactMatches = typed.filter { canonical($0.request) == normalizedPrompt }
        if exactMatches.count == 1 {
            return .matched(exactMatches[0])
        }
        if exactMatches.count > 1 {
            return .ambiguous(exactMatches.map(\.id))
        }

        if let token = correlationToken, !token.isEmpty {
            let tokenMatches = typed.filter { $0.request.contains(token) }
            if tokenMatches.count == 1 {
                return .matched(tokenMatches[0])
            }
            if tokenMatches.count > 1 {
                return .ambiguous(tokenMatches.map(\.id))
            }
        }

        return .pending
    }

    private static func canonical(_ text: String) -> String {
        TextNormalizer.normalizeLineEndings(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Background / Synchronous DB Poller

private enum PollQuery {
    case newerTasks(after: Int)
    case singleTask(id: Int)
}

private enum PollResult {
    case newerTasks(Result<[SkydiveTask], Error>)
    case singleTask(Result<SkydiveTask?, Error>)
}

private final class TaskPoller {
    private let store: TaskTracker
    private let synchronous: Bool
    private let queue = DispatchQueue(label: "skydive.taskstore.poller")
    private let lock = NSLock()
    private var inFlight = false
    private var completedResult: PollResult?

    init(store: TaskTracker, synchronous: Bool) {
        self.store = store
        self.synchronous = synchronous
    }

    func startIfIdle(_ query: PollQuery) {
        if synchronous {
            lock.lock()
            completedResult = execute(query)
            lock.unlock()
            return
        }

        lock.lock()
        guard !inFlight else {
            lock.unlock()
            return
        }
        inFlight = true
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            let result = self.execute(query)
            self.lock.lock()
            self.completedResult = result
            self.inFlight = false
            self.lock.unlock()
        }
    }

    func takeResult() -> PollResult? {
        lock.lock()
        defer { lock.unlock() }
        let res = completedResult
        completedResult = nil
        return res
    }

    private func execute(_ query: PollQuery) -> PollResult {
        switch query {
        case .newerTasks(let baselineId):
            do {
                return .newerTasks(.success(try store.tasks(after: baselineId)))
            } catch {
                return .newerTasks(.failure(error))
            }
        case .singleTask(let id):
            do {
                return .singleTask(.success(try store.task(id: id)))
            } catch {
                return .singleTask(.failure(error))
            }
        }
    }
}

// MARK: - Explicit Lifecycle State

enum NativeProgress: Equatable {
    case unavailable
    case awaitingAcceptance(baselineId: Int)
    case running(taskId: Int)
    case finished(taskId: Int, stateLabel: String, reason: String?, finishedAt: TimeInterval)
}

enum ReplyProgress: Equatable {
    case disabled
    case waiting
    case composing
    case received(String)
}

// MARK: - AskCoordinator

final class AskCoordinator {
    private let submitter: TaskSubmitter
    private let store: TaskTracker
    private let timing: LifecycleTiming
    private let clock: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void
    private let synchronousPolling: Bool
    private let makeReplyChannel: (CGRect?) -> ReplyChannel

    init(
        submitter: TaskSubmitter,
        store: TaskTracker,
        timing: LifecycleTiming = LifecycleTiming(),
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        synchronousPolling: Bool = false,
        makeReplyChannel: @escaping (CGRect?) -> ReplyChannel
    ) {
        self.submitter = submitter
        self.store = store
        self.timing = timing
        self.clock = clock
        self.sleep = sleep
        self.synchronousPolling = synchronousPolling
        self.makeReplyChannel = makeReplyChannel
    }

    func run(
        task: String,
        options: AskOptions,
        cancellation: CancellationToken = NeverCancelled(),
        reporter: ProgressReporter? = nil
    ) throws -> String {
        try cancellation.checkCancellation()

        // 1. Preflight native task store (strict for --no-reply, graceful degradation for reply mode).
        let preflightTracking = try checkNativePreflight(options: options, reporter: reporter)

        // 2. Prepare reply channel & compose final prompt.
        let channel: ReplyChannel?
        let prompt: String
        if options.mode == .collectReply {
            let replyChannel = makeReplyChannel(submitter.inspectWindowFrame())
            channel = replyChannel
            prompt = "\(task)\n\n\(replyChannel.promptInstructions)"
        } else {
            channel = nil
            prompt = task
        }

        // 3. Submit via TaskSubmitter. Right before pressing Return, capture a fresh DB baseline
        //    and open the non-activating reply panel so it is ready the instant Skydive starts.
        reporter?.report(.submitting, now: clock())
        var commitBaselineId: Int? = nil
        var nativeAvailableAtCommit = preflightTracking

        defer { channel?.close() }

        let receipt = try submitter.submit(
            prompt: prompt,
            allowActive: options.allowActive,
            cancellation: cancellation,
            beforeCommit: {
                if preflightTracking {
                    do {
                        let fresh = try store.snapshot()
                        if !fresh.activeTasks.isEmpty && !options.allowActive {
                            throw SkydiveError.preflight(.activeTaskRunning(fresh.activeTasks.map(\.id)))
                        }
                        commitBaselineId = fresh.maxTaskId
                    } catch let err as SkydiveError {
                        throw err
                    } catch {
                        if options.mode == .waitForNativeCompletion {
                            throw SkydiveError.preflight(.taskStoreUnavailable)
                        }
                        nativeAvailableAtCommit = false
                        reporter?.report(.trackingUnavailable(detail: "\(error)"), now: clock())
                    }
                }
                if let channel {
                    do {
                        try channel.open()
                    } catch {
                        throw SkydiveError.execution(.replyChannelOpenFailed("\(error)"))
                    }
                }
            }
        )

        // 4. Determine initial native lifecycle state.
        let initialNative: NativeProgress
        if let directTaskId = receipt.taskId {
            initialNative = .running(taskId: directTaskId)
        } else if nativeAvailableAtCommit, let baselineId = commitBaselineId {
            initialNative = .awaitingAcceptance(baselineId: baselineId)
        } else {
            initialNative = .unavailable
        }

        reporter?.report(.submitted(replyTitle: channel?.title), now: clock())

        // 5. Drive wait loop until reply received, native task completed, cancelled, or timed out.
        return try waitForCompletion(
            prompt: prompt,
            options: options,
            receipt: receipt,
            initialNative: initialNative,
            channel: channel,
            cancellation: cancellation,
            reporter: reporter
        )
    }

    private func checkNativePreflight(
        options: AskOptions,
        reporter: ProgressReporter?
    ) throws -> Bool {
        do {
            let snap = try store.snapshot()
            if !snap.activeTasks.isEmpty && !options.allowActive {
                throw SkydiveError.preflight(.activeTaskRunning(snap.activeTasks.map(\.id)))
            }
            return true
        } catch let err as SkydiveError {
            throw err
        } catch {
            if options.mode == .waitForNativeCompletion {
                throw SkydiveError.preflight(.taskStoreUnavailable)
            }
            reporter?.report(.trackingUnavailable(detail: "\(error)"), now: clock())
            return false
        }
    }

    private func waitForCompletion(
        prompt: String,
        options: AskOptions,
        receipt: SubmissionReceipt,
        initialNative: NativeProgress,
        channel: ReplyChannel?,
        cancellation: CancellationToken,
        reporter: ProgressReporter?
    ) throws -> String {
        let startedAt = receipt.submittedAt
        let deadline = startedAt + options.timeout
        let poller = TaskPoller(store: store, synchronous: synchronousPolling)

        var native = initialNative
        var reply: ReplyProgress = (channel == nil) ? .disabled : .waiting
        var lastDbPoll: TimeInterval? = nil
        var consecutiveDbErrors = 0
        var stuckChecksConfirmed = 0
        var nextStuckCheckAt = startedAt + timing.acceptanceCheckAfter

        while true {
            try cancellation.checkCancellation()

            let now = clock()
            let elapsed = max(0, now - startedAt)

            // Emit spinner progress
            switch native {
            case .unavailable, .awaitingAcceptance:
                reporter?.report(.awaitingAcceptance(elapsed: elapsed), now: now)
            case .running(let tid):
                reporter?.report(.running(taskId: tid, elapsed: elapsed), now: now)
            case .finished(let tid, _, _, _):
                reporter?.report(.awaitingReply(taskId: tid, elapsed: elapsed), now: now)
            }

            // Compute bounded wait slice so we never overrun the overall deadline.
            let remaining = max(0, deadline - now)
            let pollSlice = min(timing.uiPollStep, remaining)

            // 1. Poll reply channel (or sleep in --no-reply mode)
            if let channel {
                let event: ReplyEvent
                do {
                    event = try channel.poll(timeout: pollSlice)
                } catch let err as SkydiveError {
                    throw err
                } catch {
                    throw SkydiveError.execution(.replyChannelFailed("\(error)"))
                }

                switch event {
                case .pending:
                    reply = .waiting
                case .composing:
                    reply = .composing
                case .cancelled:
                    throw SkydiveError.execution(.cancelled)
                case .replied(let text):
                    channel.close()
                    let settledId = settleAfterReply(
                        native: native,
                        prompt: prompt,
                        correlationToken: channel.correlationToken,
                        deadline: deadline,
                        cancellation: cancellation
                    )
                    let finalElapsed = max(0, clock() - startedAt)
                    reporter?.report(.completed(elapsed: finalElapsed, taskId: settledId), now: clock())
                    return text
                }
            } else if pollSlice > 0 {
                sleep(pollSlice)
            }

            try cancellation.checkCancellation()

            // 2. Schedule & consume native SQLite poll without blocking the UI thread.
            let afterPoll = clock()
            let shouldPollDb = lastDbPoll.map { afterPoll - $0 >= timing.dbPollInterval } ?? true
            if shouldPollDb {
                switch native {
                case .awaitingAcceptance(let baselineId):
                    lastDbPoll = afterPoll
                    poller.startIfIdle(.newerTasks(after: baselineId))
                case .running(let tid):
                    lastDbPoll = afterPoll
                    poller.startIfIdle(.singleTask(id: tid))
                case .unavailable, .finished:
                    break
                }
            }

            if let pollResult = poller.takeResult() {
                try applyPollResult(
                    pollResult,
                    native: &native,
                    consecutiveDbErrors: &consecutiveDbErrors,
                    prompt: prompt,
                    correlationToken: channel?.correlationToken,
                    startedAt: startedAt,
                    mode: options.mode,
                    reporter: reporter
                )
            }

            // 3. Check if submission appears unaccepted (requires consecutive confirmations).
            if case .awaitingAcceptance = native, clock() >= nextStuckCheckAt {
                nextStuckCheckAt = clock() + 1.0
                if receipt.isPromptStillInInput() == true {
                    stuckChecksConfirmed += 1
                    if stuckChecksConfirmed >= timing.stuckConfirmationsRequired {
                        throw SkydiveError.execution(.submissionNotAccepted)
                    }
                } else {
                    stuckChecksConfirmed = 0
                }
            }

            // 4. Evaluate native completion rules.
            if case .finished(let tid, _, let reason, let finishedAt) = native {
                if options.mode == .waitForNativeCompletion {
                    let finalElapsed = max(0, clock() - startedAt)
                    reporter?.report(.completed(elapsed: finalElapsed, taskId: tid), now: clock())
                    return ""
                }
                // Give Skydive a short grace window after native done, and do not interrupt active composing.
                if reply != .composing && (clock() - finishedAt >= timing.postDoneGrace) {
                    throw SkydiveError.execution(.taskDoneWithoutReply(taskId: tid, reason: reason))
                }
            }

            // 5. Overall timeout check.
            if clock() >= deadline {
                throw SkydiveError.execution(.timedOut(mode: options.mode))
            }
        }
    }

    private func applyPollResult(
        _ result: PollResult,
        native: inout NativeProgress,
        consecutiveDbErrors: inout Int,
        prompt: String,
        correlationToken: String?,
        startedAt: TimeInterval,
        mode: CompletionMode,
        reporter: ProgressReporter?
    ) throws {
        let now = clock()
        let elapsed = max(0, now - startedAt)

        switch result {
        case .newerTasks(.success(let newer)):
            consecutiveDbErrors = 0
            guard case .awaitingAcceptance = native else { return }
            switch TaskMatcher.match(candidates: newer, sentPrompt: prompt, correlationToken: correlationToken) {
            case .pending, .ambiguous:
                break
            case .matched(let matched):
                reporter?.report(.accepted(taskId: matched.id, elapsed: elapsed), now: now)
                if matched.isActive {
                    native = .running(taskId: matched.id)
                } else {
                    reporter?.report(.taskFinished(taskId: matched.id, stateLabel: matched.state.label, elapsed: elapsed), now: now)
                    native = .finished(taskId: matched.id, stateLabel: matched.state.label, reason: matched.state.reason, finishedAt: now)
                }
            }

        case .singleTask(.success(let task)):
            consecutiveDbErrors = 0
            guard case .running(let tid) = native else { return }
            guard let task else {
                if mode == .waitForNativeCompletion {
                    throw SkydiveError.execution(.trackingLost(taskId: tid))
                }
                native = .unavailable
                return
            }
            if !task.isActive {
                reporter?.report(.taskFinished(taskId: tid, stateLabel: task.state.label, elapsed: elapsed), now: now)
                native = .finished(taskId: tid, stateLabel: task.state.label, reason: task.state.reason, finishedAt: now)
            }

        case .newerTasks(.failure(let err)), .singleTask(.failure(let err)):
            consecutiveDbErrors += 1
            if consecutiveDbErrors >= 5 {
                if case .running(let tid) = native, mode == .waitForNativeCompletion {
                    throw SkydiveError.execution(.trackingLost(taskId: tid))
                }
                if mode == .waitForNativeCompletion {
                    throw SkydiveError.preflight(.taskStoreUnavailable)
                }
                native = .unavailable
                reporter?.report(.trackingUnavailable(detail: "\(err)"), now: now)
            }
        }
    }

    /// Briefly waits for the just-replied native task to reach a terminal state so back-to-back
    /// CLI invocations do not race against Skydive's final speech wrap-up.
    private func settleAfterReply(
        native: NativeProgress,
        prompt: String,
        correlationToken: String?,
        deadline: TimeInterval,
        cancellation: CancellationToken
    ) -> Int? {
        guard timing.replySettleTimeout > 0 else {
            if case .running(let tid) = native { return tid }
            if case .finished(let tid, _, _, _) = native { return tid }
            return nil
        }

        let settleDeadline = min(deadline, clock() + timing.replySettleTimeout)
        let step = max(0.05, min(timing.dbPollInterval, 0.2))
        var current = native

        while clock() < settleDeadline && !cancellation.isCancelled {
            switch current {
            case .unavailable:
                return nil
            case .finished(let tid, _, _, _):
                return tid
            case .awaitingAcceptance(let baselineId):
                if let newer = try? store.tasks(after: baselineId),
                   case .matched(let matched) = TaskMatcher.match(
                       candidates: newer,
                       sentPrompt: prompt,
                       correlationToken: correlationToken
                   ) {
                    if !matched.isActive { return matched.id }
                    current = .running(taskId: matched.id)
                }
            case .running(let tid):
                if let task = try? store.task(id: tid), !task.isActive {
                    return tid
                }
            }

            let wait = min(step, max(0, settleDeadline - clock()))
            if wait <= 0 { break }
            sleep(wait)
        }

        switch current {
        case .running(let tid), .finished(let tid, _, _, _): return tid
        case .unavailable, .awaitingAcceptance: return nil
        }
    }
}
