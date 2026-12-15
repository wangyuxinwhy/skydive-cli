import Cocoa

func helpText(_ args: [String], style: Style = Style.forFD(STDOUT_FILENO)) throws -> String? {
    let flags = ["-h", "--help"]
    if args.first == "help" {
        guard args.count <= 2 else { throw Failure("invalid_help_topic") }
        switch args.dropFirst().first {
        case nil, "-h", "--help": return CLIFormat.usage(style)
        case "ask": return CLIFormat.askHelp(style)
        case "status": return CLIFormat.statusHelp(style)
        default: throw Failure("invalid_help_topic")
        }
    }
    if args.prefix(while: { $0 != "--" }).contains(where: flags.contains) {
        if args.first == "status" { return CLIFormat.statusHelp(style) }
        return args.first == "ask" ? CLIFormat.askHelp(style) : CLIFormat.usage(style)
    }
    return nil
}

struct Options {
    var allowActive = false
    var noReply = false
    var verbose = false
    var wait = 120.0
    let title = "Skydive Reply · " + UUID().uuidString.prefix(4)
    let task: String
    let prompt: String

    init(_ args: [String]) throws {
        var args = args[...]
        if args.first == "ask" { args = args.dropFirst() }
        while let arg = args.first, arg.hasPrefix("--") {
            args = args.dropFirst()
            if arg == "--" { break }
            switch arg {
            case "--allow-active": allowActive = true
            case "--no-reply": noReply = true
            case "--verbose": verbose = true
            case "--timeout", "--wait":
                guard let s = args.popFirst(), let t = Double(s), (1...1800).contains(t) else {
                    throw Failure("invalid_wait")
                }
                wait = t
            default:
                throw Failure("unknown_option")
            }
        }
        guard args.count == 1, let arg = args.first else { throw Failure("one_instruction_required") }
        let rawTask: String
        if arg == "-" {
            guard let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) else {
                throw Failure("invalid_utf8")
            }
            rawTask = input.trimmingCharacters(in: .newlines)
        } else {
            rawTask = arg
        }
        guard !rawTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawTask.utf8.contains(0),
              rawTask.utf8.count <= 65536 else {
            throw Failure("invalid_instruction")
        }
        self.task = rawTask
        if noReply {
            self.prompt = rawTask
        } else {
            self.prompt = """
            \(rawTask)

            When finished, write your final reply into the window titled "\(title)" in the bottom-right corner and click "Send".
            """
        }
    }
}

func writeStderrLine(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

enum Stage { case checking, attemptedInput, posted }

struct WaitTiming {
    var acceptTimeout: TimeInterval = 10.0
    var postDoneGrace: TimeInterval = 8.0
    var dbPollInterval: TimeInterval = 0.25
    var uiPollStep: TimeInterval = 0.1
}

private func requestMatches(_ stored: String, _ sent: String) -> Bool {
    if stored == sent { return true }
    return stored.trimmingCharacters(in: .whitespacesAndNewlines)
        == sent.trimmingCharacters(in: .whitespacesAndNewlines)
}

func ask(
    _ ui: Launcher,
    _ store: TaskTracker,
    _ opts: Options,
    _ stage: inout Stage,
    timing: WaitTiming = WaitTiming(),
    spinner: Spinner? = nil,
    now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
    makeChannel: (String, CGRect?) -> ReplyChannel?
) throws -> String {
    if opts.noReply && !store.available {
        throw Failure("task_store_unavailable")
    }

    let baseline = store.snapshot()
    if let baseline, !baseline.activeTasks.isEmpty, !opts.allowActive {
        throw Failure("active_task_running")
    }

    let first = try ui.read()
    func safe(_ s: Screen, expected: String = "") throws {
        guard s.window == first.window else { throw Failure("window_changed") }
        if s.editor != nil {
            guard let text = s.text else { throw Failure("editor_unreadable") }
            guard s.writable else { throw Failure("editor_not_writable") }
            guard text.utf8.elementsEqual(expected.utf8) else {
                throw Failure(expected.isEmpty ? "draft_present" : "input_mismatch")
            }
        }
        if s.voiceBusy { throw Failure("busy") }
        if s.voiceListening && !opts.allowActive { throw Failure("voice_listening") }
    }

    try safe(first)
    guard first.editor != nil || first.expandButton != nil else {
        throw Failure("no_safe_editor_or_expander")
    }

    spinner?.update("Submitting to Skydive…", now: now())

    var s = first
    if !s.front {
        try ui.activate()
        for _ in 0..<25 {
            ui.pause()
            s = try ui.read()
            try safe(s)
            if s.front { break }
        }
    }
    guard s.front else { throw Failure("not_frontmost") }

    if s.editor == nil {
        guard first.editor == nil, let button = s.expandButton, button == first.expandButton else {
            throw Failure("expander_changed")
        }
        try ui.expand(button)
        for _ in 0..<25 {
            ui.pause()
            s = try ui.read()
            try safe(s)
            guard s.front else { throw Failure("lost_foreground") }
            if s.editor != nil { break }
        }
    }

    guard let editor = s.editor, first.editor == nil || editor == first.editor else {
        throw Failure("editor_missing_or_changed")
    }
    if !s.focused { try ui.focus(editor) }
    for _ in 0..<20 {
        ui.pause()
        s = try ui.read()
        try safe(s)
        guard s.front, s.editor == editor else { throw Failure("target_changed") }
        if s.focused { break }
    }
    guard s.focused else { throw Failure("focus_unconfirmed") }

    stage = .attemptedInput
    try ui.insert(opts.prompt, into: editor)
    do {
        ui.pause()
        s = try ui.read()
        try safe(s, expected: opts.prompt)
        guard s.editor == editor, s.front, s.focused else { throw Failure("focus_or_editor_changed") }
        try ui.enter(editor, expected: opts.prompt)
    } catch {
        ui.clearExact(opts.prompt, from: editor)
        throw error
    }

    stage = .posted
    let startedAt = now()
    let deadline = startedAt + opts.wait
    let baselineId = baseline?.maxTaskId ?? 0

    spinner?.note(opts.noReply
        ? "submitted task; waiting for native completion"
        : "submitted task; reply window \"\(opts.title)\"")

    let channel: ReplyChannel? = opts.noReply ? nil : makeChannel(opts.title, s.frame)
    channel?.open()
    defer { channel?.close() }

    var trackedTaskId: Int? = nil
    var taskDoneAt: TimeInterval? = nil
    var lastDbPoll: TimeInterval = -1e9
    var checkedStuckEditor = false

    while true {
        let current = now()
        let elapsed = current - startedAt

        if let tid = trackedTaskId {
            let label = taskDoneAt == nil
                ? "Running task #\(tid)…"
                : "Task #\(tid) finished, waiting for reply…"
            spinner?.update(label, elapsed: elapsed, now: current)
        } else {
            spinner?.update("Waiting for Skydive to accept…", elapsed: elapsed, now: current)
        }

        // 1. Poll reply channel first for fast response.
        if let channel {
            switch channel.poll(timeout: timing.uiPollStep) {
            case .replied(let text):
                channel.close()
                // Briefly let Skydive finish marking the just-replied task done so back-to-back CLI calls don't race.
                if store.available, let tid = trackedTaskId {
                    let settleDeadline = min(deadline, now() + 3.0)
                    while now() < settleDeadline {
                        if let t = store.task(id: tid), !t.isActive { break }
                        sleep(min(timing.dbPollInterval, 0.2))
                    }
                }
                let taskTag = trackedTaskId.map { " (task #\($0))" } ?? ""
                spinner?.succeed(String(format: "Completed in %.1fs%@", now() - startedAt, taskTag))
                return text
            case .cancelled:
                spinner?.clear()
                throw Failure("cancelled")
            case .pending:
                break
            }
        } else {
            sleep(timing.uiPollStep)
        }

        // 2. Poll native Skydive task store (read-only) for lifecycle tracking.
        if store.available && (current - lastDbPoll >= timing.dbPollInterval) {
            lastDbPoll = current
            if trackedTaskId == nil {
                let newer = store.tasks(after: baselineId)
                if let matched = newer.first(where: { $0.source == "typed" && requestMatches($0.request, opts.prompt) })
                    ?? newer.first(where: { $0.source == "typed" }) {
                    trackedTaskId = matched.id
                    spinner?.note(String(format: "accepted as task #%d (state=%@, %.2fs)",
                                         matched.id, matched.state, now() - startedAt))
                    if !matched.isActive {
                        taskDoneAt = now()
                    }
                }
            } else if let tid = trackedTaskId, let currentTask = store.task(id: tid) {
                if !currentTask.isActive && taskDoneAt == nil {
                    taskDoneAt = now()
                    let reasonSuffix = currentTask.reason.map { ", reason=\($0)" } ?? ""
                    spinner?.note(String(format: "task #%d ended (state=%@%@, %.2fs)",
                                         tid, currentTask.state, reasonSuffix, now() - startedAt))
                }
            }
        }

        // 3. Detect unaccepted submission quickly instead of waiting the full timeout.
        if !checkedStuckEditor && trackedTaskId == nil && (now() - startedAt >= timing.acceptTimeout) {
            checkedStuckEditor = true
            if let after = try? ui.read(), after.editor == editor,
               let remaining = after.text, remaining.utf8.elementsEqual(opts.prompt.utf8) {
                spinner?.clear()
                throw Failure("submission_not_accepted")
            }
        }

        // 4. Handle native task completion.
        if let doneAt = taskDoneAt {
            if opts.noReply {
                let taskTag = trackedTaskId.map { " (task #\($0))" } ?? ""
                spinner?.succeed(String(format: "Completed in %.1fs%@", now() - startedAt, taskTag))
                return ""
            }
            if now() - doneAt >= timing.postDoneGrace {
                spinner?.clear()
                throw Failure("task_done_without_reply")
            }
        }

        // 5. Overall timeout.
        if now() >= deadline {
            spinner?.clear()
            throw Failure(opts.noReply ? "task_timeout" : "reply_timeout")
        }
    }
}

#if TESTS
runTests()
#else
let args = Array(CommandLine.arguments.dropFirst())
let outStyle = Style.forFD(STDOUT_FILENO)
let errStyle = Style.forFD(STDERR_FILENO)
var stage = Stage.checking
var code: Int32 = 2
var activeSpinner: Spinner? = nil

do {
    if args.isEmpty {
        writeStderrLine(CLIFormat.usage(errStyle))
        exit(2)
    }
    if args == ["-V"] || args == ["--version"] {
        print("skydive \(CLIFormat.version)")
        exit(0)
    }
    if let text = try helpText(args, style: outStyle) {
        print(text)
        exit(0)
    }
    if args == ["status"] {
        code = 1
        let launcher = try MacLauncher()
        let state = try launcher.read()
        let snapshot = SQLiteTaskStore().snapshot()
        print(CLIFormat.status(
            pid: launcher.process.processIdentifier,
            screen: state,
            snapshot: snapshot,
            canPostEvents: CGPreflightPostEventAccess(),
            style: outStyle
        ))
        exit(0)
    }

    let options = try Options(args)
    code = 1
    guard let path = Bundle.main.executablePath else { throw Failure("executable_unavailable") }
    let fd = open(path, O_RDONLY)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure("send_lock_unavailable") }
    defer { close(fd) }

    let ui = try MacLauncher()
    let store = SQLiteTaskStore()
    guard CGPreflightPostEventAccess() else { throw Failure("post_event_access_missing") }

    let spinner = Spinner(verbose: options.verbose)
    activeSpinner = spinner
    let reply = try ask(ui, store, options, &stage, spinner: spinner) { title, frame in
        ReplyPanelChannel(title: title, nearAXFrame: frame)
    }
    if !options.noReply {
        print(reply, terminator: reply.hasSuffix("\n") ? "" : "\n")
    }
} catch {
    activeSpinner?.clear()
    let reason = (error as? Failure)?.reason ?? "unexpected_error"
    if code != 2 && stage == .posted { code = 3 }
    writeStderrLine(CLIFormat.error(reason: reason, stage: stage, isUsage: code == 2, style: errStyle))
    exit(code)
}
#endif
