import Cocoa

// MARK: - Test Harness & Shared Mocks

private var passedTests = 0

private func runTest(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        passedTests += 1
        print("  ✓ \(name)")
    } catch {
        fputs("  ✗ \(name): \(error)\n", stderr)
        exit(1)
    }
}

private struct AssertionFailed: Error, CustomStringConvertible {
    let description: String
}

private func assertTrue(_ condition: Bool, _ message: String, line: Int = #line) throws {
    if !condition { throw AssertionFailed(description: "line \(line): \(message)") }
}

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", line: Int = #line) throws {
    if actual != expected {
        let prefix = message.isEmpty ? "" : "\(message) — "
        throw AssertionFailed(description: "line \(line): \(prefix)expected \(expected), got \(actual)")
    }
}

private func assertThrows(_ expected: SkydiveError, line: Int = #line, _ body: () throws -> Void) throws {
    do {
        try body()
        throw AssertionFailed(description: "line \(line): expected error \(expected), but succeeded")
    } catch let err as SkydiveError {
        if err != expected {
            throw AssertionFailed(description: "line \(line): expected \(expected), got \(err)")
        }
    }
}

private final class TestClock {
    private(set) var now: TimeInterval = 0

    func advance(by delta: TimeInterval) {
        precondition(delta > 0, "TestClock must advance strictly forward")
        now += delta
    }
}

private final class ManualCancellation: CancellationToken {
    var isCancelled = false
}

private final class MockLauncherUI: LauncherUI {
    let window = AXUIElementCreateApplication(100)
    let editorElement = AXUIElementCreateApplication(200)
    let expandElement = AXUIElementCreateApplication(300)

    var editor: EditorState = .ready(EditorSnapshot(text: "", isFocused: true, isWritable: true))
    var hasEditorElement = true
    var hasExpandElement = false
    var isFrontmost = true
    var voice: VoiceState? = nil
    var slowConnection = false

    var pasteShouldFail = false
    var pasteMutatesTextEvenOnFailure = false
    var clearOnReturn = true
    var onRead: ((MockLauncherUI, Int) -> Void)?

    private(set) var actions: [String] = []
    private(set) var readCount = 0

    func read() throws -> AXLauncherSnapshot {
        readCount += 1
        onRead?(self, readCount)
        return AXLauncherSnapshot(
            window: window,
            expandButton: hasExpandElement ? expandElement : nil,
            editor: hasEditorElement ? editorElement : nil,
            screen: LauncherScreen(
                editor: editor,
                isFrontmost: isFrontmost,
                voice: voice,
                slowConnection: slowConnection,
                windowFrame: CGRect(x: 100, y: 100, width: 400, height: 100)
            )
        )
    }

    func activate() throws {
        actions.append("activate")
        isFrontmost = true
    }

    func expand(_ button: AXUIElement) throws {
        actions.append("expand")
        hasEditorElement = true
        editor = .ready(EditorSnapshot(text: "", isFocused: false, isWritable: true))
    }

    func focus(_ editor: AXUIElement) throws {
        actions.append("focus")
        if case .ready(let snap) = self.editor {
            self.editor = .ready(EditorSnapshot(text: snap.text, isFocused: true, isWritable: snap.isWritable))
        }
    }

    func paste(_ text: String, into editor: AXUIElement, timeout: TimeInterval) throws {
        actions.append("paste")
        if pasteShouldFail {
            if pasteMutatesTextEvenOnFailure, case .ready(let snap) = self.editor {
                self.editor = .ready(EditorSnapshot(text: text, isFocused: snap.isFocused, isWritable: snap.isWritable))
            }
            throw SkydiveError.submission(.insertFailed)
        }
        if case .ready(let snap) = self.editor {
            self.editor = .ready(EditorSnapshot(text: text, isFocused: snap.isFocused, isWritable: snap.isWritable))
        }
    }

    func pressReturn(on editor: AXUIElement, expected: String) throws {
        actions.append("return")
        if clearOnReturn, case .ready(let snap) = self.editor {
            self.editor = .ready(EditorSnapshot(text: "", isFocused: snap.isFocused, isWritable: snap.isWritable))
        }
    }

    func clearExact(_ expected: String, from editor: AXUIElement) {
        if case .ready(let snap) = self.editor,
           TextNormalizer.normalizeLineEndings(snap.text).utf8.elementsEqual(expected.utf8) {
            actions.append("clear")
            self.editor = .ready(EditorSnapshot(text: "", isFocused: snap.isFocused, isWritable: snap.isWritable))
        }
    }

    func pause(_ interval: TimeInterval) {}
}

private final class MockTaskStore: TaskTracker {
    var snapshotError: Error? = nil
    var queryError: Error? = nil
    var maxId = 100
    var activeTasks: [SkydiveTask] = []
    var tasksById: [Int: SkydiveTask] = [:]
    var onQuery: ((Int) -> Void)?
    private(set) var queryCount = 0

    func snapshot() throws -> StoreSnapshot {
        if let err = snapshotError { throw err }
        return StoreSnapshot(maxTaskId: maxId, activeTasks: activeTasks, decodeFailures: 0)
    }

    func tasks(after id: Int) throws -> [SkydiveTask] {
        queryCount += 1
        onQuery?(queryCount)
        if let err = queryError { throw err }
        return tasksById.values.filter { $0.id > id }.sorted { $0.id < $1.id }
    }

    func task(id: Int) throws -> SkydiveTask? {
        queryCount += 1
        onQuery?(queryCount)
        if let err = queryError { throw err }
        return tasksById[id]
    }
}

private final class MockReplyChannel: ReplyChannel {
    let title: String
    let correlationToken: String
    var promptInstructions: String { "Reply into \(title)." }

    var events: [ReplyEvent] = []
    var openError: Error? = nil
    private(set) var openCount = 0
    private(set) var closeCount = 0
    private let clock: TestClock
    var onPoll: (() -> Void)?

    init(token: String = "TEST1234", clock: TestClock) {
        self.title = "Skydive Reply · \(token)"
        self.correlationToken = self.title
        self.clock = clock
    }

    func open() throws {
        if let err = openError { throw err }
        openCount += 1
    }

    func poll(timeout: TimeInterval) throws -> ReplyEvent {
        onPoll?()
        clock.advance(by: max(0.05, timeout))
        return events.isEmpty ? .pending : events.removeFirst()
    }

    func close() {
        closeCount += 1
    }
}

private let fastSubmissionTiming = SubmissionTiming(
    activationTimeout: 1.0,
    expansionTimeout: 1.0,
    focusTimeout: 1.0,
    pasteTimeout: 0.5,
    pollInterval: 0.05
)

private let fastLifecycleTiming = LifecycleTiming(
    acceptanceCheckAfter: 0.6,
    stuckConfirmationsRequired: 2,
    postDoneGrace: 0.5,
    replySettleTimeout: 0.4,
    dbPollInterval: 0.0,
    uiPollStep: 0.1
)

// MARK: - Individual Test Cases

private func testCLIParserAndNormalizer() throws {
    try assertEqual(try CLIParser.parse(["--version"]), .version)
    try assertEqual(try CLIParser.parse(["-V"]), .version)
    try assertEqual(try CLIParser.parse(["help"]), .help(.overview))
    try assertEqual(try CLIParser.parse(["help", "ask"]), .help(.ask))
    try assertEqual(try CLIParser.parse(["status", "--help"]), .help(.status))
    try assertEqual(try CLIParser.parse(["status"]), .status)
    try assertThrows(.argument(.unknownHelpTopic("bogus"))) {
        _ = try CLIParser.parse(["help", "bogus"])
    }

    // `-- -` should treat "-" as literal text rather than stdin.
    let literalDash = try CLIParser.parse(["--", "-"])
    try assertEqual(literalDash, .ask(AskOptions(mode: .collectReply, timeout: 120, allowActive: false, verbose: false), .literal("-")))

    let stdinCmd = try CLIParser.parse(["--no-reply", "--timeout", "45", "-"])
    try assertEqual(stdinCmd, .ask(AskOptions(mode: .waitForNativeCompletion, timeout: 45, allowActive: false, verbose: false), .standardInput))

    try assertEqual(try TextNormalizer.validateTask("line1\r\nline2\rline3"), "line1\nline2\nline3")
    try assertThrows(.argument(.emptyInstruction)) {
        _ = try TextNormalizer.validateTask("   \n\t ")
    }
}

private func testErrorFormattingAndPartialStatus() throws {
    let plain = Style(color: false)
    let formattedError = CLIFormat.error(.preflight(.activeTaskRunning([101])), style: plain)
    try assertTrue(formattedError.contains("error[active_task_running]:"), "must include stable error code")
    try assertTrue(formattedError.contains("hint:"), "must include actionable hint")

    // Status should still render all rows even when Accessibility permission is missing.
    let diag = LauncherDiagnostics(
        app: .running(pid: 99),
        accessibilityTrusted: false,
        canPostEvents: true,
        screen: nil,
        screenError: nil
    )
    let rendered = CLIFormat.status(
        diagnostics: diag,
        storeResult: .success(StoreSnapshot(maxTaskId: 12, activeTasks: [], decodeFailures: 0)),
        style: plain
    )
    try assertTrue(!rendered.healthy, "missing accessibility should mark status unhealthy")
    try assertTrue(rendered.text.contains("App") && rendered.text.contains("Tasks") && rendered.text.contains("accessibility ✗"), "must render partial diagnostics")
}

private func testSubmissionSafetyAndPasteRollback() throws {
    let clock = TestClock()

    // Draft present blocks before any action.
    do {
        let ui = MockLauncherUI()
        ui.editor = .ready(EditorSnapshot(text: "user draft", isFocused: true, isWritable: true))
        let submitter = AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now })
        try assertThrows(.submission(.draftPresent)) {
            _ = try submitter.submit(prompt: "hello", allowActive: false, cancellation: NeverCancelled()) {}
        }
        try assertEqual(ui.actions, [])
    }

    // Paste error that still mutated editor triggers exact cleanup.
    do {
        let ui = MockLauncherUI()
        ui.pasteShouldFail = true
        ui.pasteMutatesTextEvenOnFailure = true
        let submitter = AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now })
        try assertThrows(.submission(.insertFailed)) {
            _ = try submitter.submit(prompt: "hello", allowActive: false, cancellation: NeverCancelled()) {}
        }
        try assertEqual(ui.actions, ["paste", "clear"])
    }

    // Focus loss right before Return triggers exact cleanup.
    do {
        let ui = MockLauncherUI()
        ui.onRead = { mock, count in
            if count == 2, case .ready(let snap) = mock.editor {
                mock.editor = .ready(EditorSnapshot(text: snap.text, isFocused: false, isWritable: true))
            }
        }
        let submitter = AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now })
        try assertThrows(.submission(.targetChanged(detail: "lost focus before Return"))) {
            _ = try submitter.submit(prompt: "hello", allowActive: false, cancellation: NeverCancelled()) {}
        }
        try assertEqual(ui.actions, ["paste", "clear"])
    }
}

private func testTaskMatchingDoesNotFallbackToUnrelatedTask() throws {
    let unrelated = SkydiveTask(id: 101, state: .done(reason: "success"), source: "typed", request: "some other task", created: nil, deactivated: nil)
    let target = SkydiveTask(id: 102, state: .active, source: "typed", request: "my task\n\nReply into Skydive Reply · ABCD1234.", created: nil, deactivated: nil)

    // H1 regression: unrelated typed task must stay .pending, never falsely match.
    try assertEqual(
        TaskMatcher.match(candidates: [unrelated], sentPrompt: target.request, correlationToken: "Skydive Reply · ABCD1234"),
        .pending
    )

    // Exact match succeeds even alongside unrelated tasks.
    try assertEqual(
        TaskMatcher.match(candidates: [unrelated, target], sentPrompt: target.request, correlationToken: "Skydive Reply · ABCD1234"),
        .matched(target)
    )

    // Duplicate identical requests return .ambiguous instead of guessing.
    let duplicate = SkydiveTask(id: 103, state: .active, source: "typed", request: target.request, created: nil, deactivated: nil)
    try assertEqual(
        TaskMatcher.match(candidates: [target, duplicate], sentPrompt: target.request, correlationToken: nil),
        .ambiguous([102, 103])
    )
}

private func testTaskStoreFailureDegradesSafelyAndNeverFallsBackToZero() throws {
    let clock = TestClock()

    // In --no-reply mode, DB failure must block before submitting.
    do {
        let ui = MockLauncherUI()
        let store = MockTaskStore()
        store.snapshotError = TaskStoreError.openFailed(14)
        let coordinator = AskCoordinator(
            submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
            store: store,
            timing: fastLifecycleTiming,
            clock: { clock.now },
            sleep: { clock.advance(by: $0) },
            synchronousPolling: true,
            makeReplyChannel: { _ in MockReplyChannel(clock: clock) }
        )
        let opts = AskOptions(mode: .waitForNativeCompletion, timeout: 10, allowActive: false, verbose: false)
        try assertThrows(.preflight(.taskStoreUnavailable)) {
            _ = try coordinator.run(task: "Tile windows", options: opts)
        }
        try assertEqual(ui.actions, [])
    }

    // H2 regression: in reply mode, if snapshot() fails, tracking becomes unavailable (never baseline=0)
    // so historical done tasks in the store cannot trigger false task_done_without_reply.
    do {
        let ui = MockLauncherUI()
        let store = MockTaskStore()
        store.snapshotError = TaskStoreError.queryFailed(5)
        store.tasksById[1] = SkydiveTask(id: 1, state: .done(reason: "success"), source: "typed", request: "old", created: nil, deactivated: nil)

        let channel = MockReplyChannel(clock: clock)
        channel.events = [.pending, .pending, .replied("Answer from reply panel.")]

        let coordinator = AskCoordinator(
            submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
            store: store,
            timing: fastLifecycleTiming,
            clock: { clock.now },
            sleep: { clock.advance(by: $0) },
            synchronousPolling: true,
            makeReplyChannel: { _ in channel }
        )
        let opts = AskOptions(mode: .collectReply, timeout: 10, allowActive: false, verbose: false)
        let reply = try coordinator.run(task: "Check calculator", options: opts)
        try assertEqual(reply, "Answer from reply panel.")
        try assertEqual(store.queryCount, 0, "should not query tasks(after: 0) when baseline snapshot failed")
    }
}

private func testReplyBeforeAcceptanceSettlesWithoutSpinLoop() throws {
    let clock = TestClock()
    let ui = MockLauncherUI()
    let store = MockTaskStore()
    let channel = MockReplyChannel(token: "FAST9999", clock: clock)
    channel.events = [.replied("42")]

    // H4 + M18 regression: reply arrives on the very first poll (before DB acceptance poll),
    // and dbPollInterval is 0.0. Settle must advance clock safely without an infinite loop.
    let expectedPrompt = "Compute 6 * 7\n\n\(channel.promptInstructions)"
    store.tasksById[101] = SkydiveTask(id: 101, state: .active, source: "typed", request: expectedPrompt, created: nil, deactivated: nil)
    store.onQuery = { count in
        if count >= 2 {
            store.tasksById[101] = SkydiveTask(id: 101, state: .done(reason: "success"), source: "typed", request: expectedPrompt, created: nil, deactivated: nil)
        }
    }

    let coordinator = AskCoordinator(
        submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
        store: store,
        timing: fastLifecycleTiming,
        clock: { clock.now },
        sleep: { clock.advance(by: $0) },
        synchronousPolling: true,
        makeReplyChannel: { _ in channel }
    )

    let opts = AskOptions(mode: .collectReply, timeout: 10, allowActive: false, verbose: false)
    let reply = try coordinator.run(task: "Compute 6 * 7", options: opts)
    try assertEqual(reply, "42")
    try assertTrue(store.queryCount >= 2, "settle should match and observe task completion")
    try assertTrue(channel.openCount == 1 && channel.closeCount >= 1, "reply channel should be opened once and closed")
}

private func testComposingReplyExtendsPastPostDoneGrace() throws {
    let clock = TestClock()
    let ui = MockLauncherUI()
    let store = MockTaskStore()
    let channel = MockReplyChannel(token: "COMP1234", clock: clock)
    // Native task ends quickly, but user/Skydive is actively composing past the 0.5s postDoneGrace, then clicks Send.
    channel.events = [.pending, .composing, .composing, .composing, .composing, .composing, .composing, .replied("Finished typing.")]

    let expectedPrompt = "Write summary\n\n\(channel.promptInstructions)"
    store.tasksById[101] = SkydiveTask(id: 101, state: .done(reason: "success"), source: "typed", request: expectedPrompt, created: nil, deactivated: nil)

    let coordinator = AskCoordinator(
        submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
        store: store,
        timing: fastLifecycleTiming,
        clock: { clock.now },
        sleep: { clock.advance(by: $0) },
        synchronousPolling: true,
        makeReplyChannel: { _ in channel }
    )

    let opts = AskOptions(mode: .collectReply, timeout: 10, allowActive: false, verbose: false)
    let reply = try coordinator.run(task: "Write summary", options: opts)
    try assertEqual(reply, "Finished typing.")
}

private func testNoReplyLifecycleTracksExactTask() throws {
    let clock = TestClock()
    let ui = MockLauncherUI()
    let store = MockTaskStore()
    store.onQuery = { count in
        if count == 1 {
            // Unrelated task arrives first — must be ignored!
            store.tasksById[101] = SkydiveTask(id: 101, state: .done(reason: "success"), source: "typed", request: "unrelated", created: nil, deactivated: nil)
        } else if count == 2 {
            store.tasksById[102] = SkydiveTask(id: 102, state: .active, source: "typed", request: "Tile windows", created: nil, deactivated: nil)
        } else if count >= 4 {
            store.tasksById[102] = SkydiveTask(id: 102, state: .done(reason: "success"), source: "typed", request: "Tile windows", created: nil, deactivated: nil)
        }
    }

    let coordinator = AskCoordinator(
        submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
        store: store,
        timing: fastLifecycleTiming,
        clock: { clock.now },
        sleep: { clock.advance(by: $0) },
        synchronousPolling: true,
        makeReplyChannel: { _ in fatalError("--no-reply must not construct reply channel") }
    )

    let opts = AskOptions(mode: .waitForNativeCompletion, timeout: 10, allowActive: false, verbose: false)
    let out = try coordinator.run(task: "Tile windows", options: opts)
    try assertEqual(out, "")
    try assertTrue(store.queryCount >= 4, "must wait for matching task #102 instead of stopping at #101")
}

private func testTaskDoneWithoutReplyExitsEarly() throws {
    let clock = TestClock()
    let ui = MockLauncherUI()
    let store = MockTaskStore()
    let channel = MockReplyChannel(token: "NORP1234", clock: clock)

    let expectedPrompt = "Do work\n\n\(channel.promptInstructions)"
    store.tasksById[101] = SkydiveTask(id: 101, state: .done(reason: "success"), source: "typed", request: expectedPrompt, created: nil, deactivated: nil)

    let coordinator = AskCoordinator(
        submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
        store: store,
        timing: fastLifecycleTiming,
        clock: { clock.now },
        sleep: { clock.advance(by: $0) },
        synchronousPolling: true,
        makeReplyChannel: { _ in channel }
    )

    let opts = AskOptions(mode: .collectReply, timeout: 120, allowActive: false, verbose: false)
    try assertThrows(.execution(.taskDoneWithoutReply(taskId: 101, reason: "success"))) {
        _ = try coordinator.run(task: "Do work", options: opts)
    }
    try assertTrue(clock.now < 5.0, "should exit right after grace period instead of waiting 120s")
}

private func testUnacceptedSubmissionRequiresConsecutiveConfirmation() throws {
    let clock = TestClock()
    let ui = MockLauncherUI()
    ui.clearOnReturn = false
    let store = MockTaskStore()
    let channel = MockReplyChannel(token: "STUCK123", clock: clock)

    let coordinator = AskCoordinator(
        submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
        store: store,
        timing: fastLifecycleTiming,
        clock: { clock.now },
        sleep: { clock.advance(by: $0) },
        synchronousPolling: true,
        makeReplyChannel: { _ in channel }
    )

    let opts = AskOptions(mode: .collectReply, timeout: 120, allowActive: false, verbose: false)
    try assertThrows(.execution(.submissionNotAccepted)) {
        _ = try coordinator.run(task: "Stuck prompt", options: opts)
    }
    try assertTrue(clock.now < 5.0, "should detect stuck prompt well before 120s timeout")
}

private func testCooperativeSignalCancellation() throws {
    let clock = TestClock()
    let ui = MockLauncherUI()
    let store = MockTaskStore()
    let cancel = ManualCancellation()
    let channel = MockReplyChannel(token: "INT12345", clock: clock)
    var polls = 0
    channel.onPoll = {
        polls += 1
        if polls == 2 { cancel.isCancelled = true }
    }

    let coordinator = AskCoordinator(
        submitter: AXTaskSubmitter(ui: ui, timing: fastSubmissionTiming, clock: { clock.now }),
        store: store,
        timing: fastLifecycleTiming,
        clock: { clock.now },
        sleep: { clock.advance(by: $0) },
        synchronousPolling: true,
        makeReplyChannel: { _ in channel }
    )

    let opts = AskOptions(mode: .collectReply, timeout: 120, allowActive: false, verbose: false)
    try assertThrows(.interrupted) {
        _ = try coordinator.run(task: "Long task", options: opts, cancellation: cancel)
    }
    try assertEqual(SkydiveError.interrupted.exitCode, 130)
    try assertTrue(channel.closeCount >= 1, "reply channel must be closed on interrupt")
}

private func testHiddenReplyPanelValidation() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let panel = ReplyPanel(title: "Skydive Reply · TEST1234")
    let buttons = panel.contentView!.subviews.compactMap { $0 as? NSButton }
    let send = buttons.first { $0.title == "Send" }!
    try assertEqual(send.keyEquivalentModifierMask, .command, "Send shortcut must require Command to preserve Return for IME/newlines")
    try assertTrue(!panel.isVisible && !panel.isComposing, "empty hidden panel should not report composing")

    panel.input.string = "   "
    send.performClick(nil)
    try assertEqual(panel.reply, nil, "blank reply must be ignored")

    panel.input.string = "12 × 12 = 144."
    try assertTrue(panel.isComposing, "non-empty input should report composing")
    send.performClick(nil)
    try assertEqual(panel.reply, "12 × 12 = 144.")
}

func runTests() {
    print("Running skydive-cli unit tests:")
    runTest("CLIParser & TextNormalizer", testCLIParserAndNormalizer)
    runTest("Error formatting & partial status diagnostics", testErrorFormattingAndPartialStatus)
    runTest("Submission safety & paste rollback", testSubmissionSafetyAndPasteRollback)
    runTest("TaskMatcher rejects unrelated tasks (H1)", testTaskMatchingDoesNotFallbackToUnrelatedTask)
    runTest("TaskStore failure degrades without baseline=0 (H2)", testTaskStoreFailureDegradesSafelyAndNeverFallsBackToZero)
    runTest("Reply before acceptance settles cleanly (H4/M18)", testReplyBeforeAcceptanceSettlesWithoutSpinLoop)
    runTest("Composing reply extends past postDoneGrace (H4)", testComposingReplyExtendsPastPostDoneGrace)
    runTest("--no-reply tracks exact native task", testNoReplyLifecycleTracksExactTask)
    runTest("Native done without reply exits early", testTaskDoneWithoutReplyExitsEarly)
    runTest("Unaccepted submission detection", testUnacceptedSubmissionRequiresConsecutiveConfirmation)
    runTest("Cooperative signal cancellation (H3)", testCooperativeSignalCancellation)
    runTest("Hidden ReplyPanel IME & submission guards", testHiddenReplyPanelValidation)
    print("All \(passedTests) tests passed.")
}
