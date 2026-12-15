import Cocoa

// Purely offline test suite: no activation, AX writes, OS keystrokes or visible windows.
private final class MockLauncher: Launcher {
    let editor = AXUIElementCreateApplication(200)
    var screen = Screen(window: AXUIElementCreateApplication(100))
    var changes: ((MockLauncher, Int) -> Void)?
    var actions: [String] = []
    var reads = 0

    init() {
        screen.editor = editor
        screen.text = ""
        screen.front = true
        screen.focused = true
        screen.writable = true
    }

    func read() -> Screen {
        reads += 1
        changes?(self, reads)
        return screen
    }
    func activate() { actions.append("activate"); screen.front = true }
    func expand(_ button: AXUIElement) { actions.append("expand"); screen.editor = editor; screen.text = "" }
    func focus(_ editor: AXUIElement) { actions.append("focus"); screen.focused = true }
    func insert(_ text: String, into editor: AXUIElement) { actions.append("insert"); screen.text = text }
    func enter(_ editor: AXUIElement, expected: String) {
        precondition(screen.text == expected && screen.front && screen.focused)
        actions.append("return")
        screen.text = ""
    }
    func clearExact(_ expected: String, from editor: AXUIElement) {
        if screen.text == expected {
            actions.append("clear")
            screen.text = ""
        }
    }
    func pause() {}
}

private final class MockTaskStore: TaskTracker {
    var available = true
    var maxId = 100
    var activeTasks: [SkydiveTask] = []
    var tasksById: [Int: SkydiveTask] = [:]
    var onQuery: ((Int) -> Void)?
    private var polls = 0

    func snapshot() -> StoreSnapshot? {
        guard available else { return nil }
        return StoreSnapshot(maxTaskId: maxId, activeTasks: activeTasks)
    }

    func tasks(after id: Int) -> [SkydiveTask] {
        polls += 1
        onQuery?(polls)
        return tasksById.values.filter { $0.id > id }.sorted { $0.id < $1.id }
    }

    func task(id: Int) -> SkydiveTask? {
        polls += 1
        onQuery?(polls)
        return tasksById[id]
    }
}

private final class MockReplyChannel: ReplyChannel {
    var opened = false
    var closed = false
    var events: [ReplyEvent] = []
    var onPoll: (() -> Void)?

    func open() { opened = true }
    func poll(timeout: TimeInterval) -> ReplyEvent {
        onPoll?()
        return events.isEmpty ? .pending : events.removeFirst()
    }
    func close() { closed = true }
}

func runTests() {
    // 1. Help & option parsing
    let plain = Style(color: false)
    for args in [["help"], ["-h"], ["--help"]] {
        precondition((try! helpText(args, style: plain)) == CLIFormat.usage(plain))
    }
    for topic in ["ask", "status"] {
        let text = try! helpText(["help", topic], style: plain)
        precondition(text != nil && text == (try! helpText([topic, "--help"], style: plain)))
    }
    do {
        _ = try helpText(["help", "unknown"], style: plain)
        fatalError("unknown help topic must throw")
    } catch { precondition((error as? Failure)?.reason == "invalid_help_topic") }
    precondition((try! helpText(["--", "--help"], style: plain)) == nil)

    let o1 = try! Options(["--timeout", "180", "Do something"])
    precondition(o1.wait == 180 && !o1.noReply && o1.prompt.contains(o1.title))
    let o2 = try! Options(["--no-reply", "--wait", "45", "Pure run"])
    precondition(o2.wait == 45 && o2.noReply && o2.prompt == "Pure run")
    let statusPlain = CLIFormat.status(
        pid: 42,
        screen: MockLauncher().screen,
        snapshot: StoreSnapshot(maxTaskId: 10, activeTasks: []),
        canPostEvents: true,
        style: plain
    )
    precondition(statusPlain.contains("Skydive") && statusPlain.contains("idle") && !statusPlain.contains("\u{1B}["))
    print("PASS: help routing, option parsing, and status formatting")

    let fastTiming = WaitTiming(acceptTimeout: 1.0, postDoneGrace: 0.5, dbPollInterval: 0.0, uiPollStep: 0.1)

    // 2. Safety gates (draft, voice busy, active native task, clearExact on focus loss)
    func expectBlocked(
        _ reason: String,
        opts: Options = try! Options(["测试任务"]),
        actions: [String] = [],
        setupStore: (MockTaskStore) -> Void = { _ in },
        change: @escaping (MockLauncher, Int) -> Void = { _, _ in }
    ) {
        let ui = MockLauncher()
        ui.changes = change
        let store = MockTaskStore()
        setupStore(store)
        var stage = Stage.checking
        do {
            _ = try ask(ui, store, opts, &stage, timing: fastTiming, now: { 0 }, sleep: { _ in }) { _, _ in
                fatalError("should not open channel")
            }
            fatalError("expected failure \(reason)")
        } catch {
            let got = (error as? Failure)?.reason ?? "\(error)"
            precondition(got == reason && ui.actions == actions, "expected \(reason)/\(actions), got \(got)/\(ui.actions)")
        }
    }

    expectBlocked("draft_present", change: { u, _ in u.screen.text = "已有草稿" })
    expectBlocked("busy", change: { u, _ in u.screen.voice = "Working" })
    expectBlocked("voice_listening", change: { u, _ in u.screen.voice = "Listening" })
    expectBlocked("no_safe_editor_or_expander", change: { u, _ in u.screen.editor = nil })
    expectBlocked("active_task_running", setupStore: { s in
        s.activeTasks = [SkydiveTask(id: 101, state: "active", source: "typed", request: "other", reason: nil, created: nil, deactivated: nil)]
    })
    expectBlocked("draft_present", opts: try! Options(["--allow-active", "测试"]), setupStore: { s in
        s.activeTasks = [SkydiveTask(id: 101, state: "active", source: "typed", request: "other", reason: nil, created: nil, deactivated: nil)]
    }, change: { u, _ in u.screen.text = "草稿" })
    // Focus loss after insert should clear only exact inserted prompt
    expectBlocked("focus_or_editor_changed", actions: ["insert", "clear"], change: { u, n in
        if n == 3 { u.screen.focused = false }
    })
    expectBlocked("task_store_unavailable", opts: try! Options(["--no-reply", "测试"]), setupStore: { s in
        s.available = false
    })
    print("PASS: safety gates, native active-task guard, and exact cleanup on focus loss")

    // 3. Normal full flow with reply channel
    do {
        let ui = MockLauncher()
        ui.screen.front = false; ui.screen.focused = false; ui.screen.editor = nil
        ui.screen.expandButton = AXUIElementCreateApplication(400)
        let store = MockTaskStore()
        let opts = try! Options(["打开计算器算 173 × 29"])
        var clock: TimeInterval = 0
        let ch = MockReplyChannel()
        ch.events = [.pending, .replied("结果是 5,017。")]
        ch.onPoll = { clock += 0.2 }
        var stage = Stage.checking
        let reply = try! ask(ui, store, opts, &stage, timing: fastTiming, now: { clock }, sleep: { clock += $0 }) { _, _ in ch }
        precondition(reply == "结果是 5,017。" && stage == .posted && ch.opened && ch.closed)
        precondition(ui.actions == ["activate", "expand", "focus", "insert", "return"])
    }

    // 4. --no-reply mode tracks native task active -> done
    do {
        let ui = MockLauncher()
        let store = MockTaskStore()
        let opts = try! Options(["--no-reply", "排列窗口"])
        var clock: TimeInterval = 0
        store.onQuery = { poll in
            if poll == 1 {
                store.tasksById[101] = SkydiveTask(id: 101, state: "active", source: "typed", request: opts.prompt, reason: nil, created: nil, deactivated: nil)
            } else if poll >= 3 {
                store.tasksById[101] = SkydiveTask(id: 101, state: "done", source: "typed", request: opts.prompt, reason: "success", created: nil, deactivated: nil)
            }
        }
        var stage = Stage.checking
        let res = try! ask(ui, store, opts, &stage, timing: fastTiming, now: { clock }, sleep: { clock += $0 }) { _, _ in
            fatalError("no-reply must not open reply panel")
        }
        precondition(res.isEmpty && stage == .posted)
    }

    // 5. Native task finishes without reply -> exits cleanly after grace period instead of full timeout
    do {
        let ui = MockLauncher()
        let store = MockTaskStore()
        let opts = try! Options(["--timeout", "120", "回答一个问题"])
        var clock: TimeInterval = 0
        let ch = MockReplyChannel()
        ch.onPoll = { clock += 0.2 }
        store.onQuery = { poll in
            if poll == 1 {
                store.tasksById[101] = SkydiveTask(id: 101, state: "active", source: "typed", request: opts.prompt, reason: nil, created: nil, deactivated: nil)
            } else if poll >= 2 {
                store.tasksById[101] = SkydiveTask(id: 101, state: "done", source: "typed", request: opts.prompt, reason: "success", created: nil, deactivated: nil)
            }
        }
        var stage = Stage.checking
        do {
            _ = try ask(ui, store, opts, &stage, timing: fastTiming, now: { clock }, sleep: { clock += $0 }) { _, _ in ch }
            fatalError("expected task_done_without_reply")
        } catch {
            precondition((error as? Failure)?.reason == "task_done_without_reply" && clock < 5.0 && ch.closed)
        }
    }

    // 6. Unaccepted submission detected quickly when prompt remains in editor
    do {
        let ui = MockLauncher()
        let store = MockTaskStore()
        let opts = try! Options(["--timeout", "120", "未接收任务"])
        // Override enter behavior by putting text back on read after return
        var clock: TimeInterval = 0
        let ch = MockReplyChannel()
        ch.onPoll = {
            clock += 0.3
            ui.screen.text = opts.prompt
        }
        var stage = Stage.checking
        do {
            _ = try ask(ui, store, opts, &stage, timing: fastTiming, now: { clock }, sleep: { clock += $0 }) { _, _ in ch }
            fatalError("expected submission_not_accepted")
        } catch {
            precondition((error as? Failure)?.reason == "submission_not_accepted" && clock < 5.0)
        }
    }
    print("PASS: reply flow, --no-reply lifecycle, task_done_without_reply, and unaccepted detection")

    // 7. Hidden AppKit ReplyPanel unit check
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let panel = ReplyPanel(title: "Skydive Reply · TEST")
    let buttons = panel.contentView!.subviews.compactMap { $0 as? NSButton }
    let send = buttons.first { $0.title == "Send" }!
    precondition(!panel.isVisible && panel.input.frame.width > 0)
    panel.input.string = "   "
    send.performClick(nil)
    precondition(panel.reply == nil)
    panel.input.string = "Natural language reply"
    send.performClick(nil)
    precondition(panel.reply == "Natural language reply" && !panel.isVisible)
    print("PASS: hidden AppKit ReplyPanel validation")
}
