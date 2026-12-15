import Foundation

struct Style {
    let color: Bool
    let supportsControlSequences: Bool

    init(color: Bool, supportsControlSequences: Bool = false) {
        self.color = color
        self.supportsControlSequences = supportsControlSequences
    }

    static func forFD(_ fd: Int32) -> Style {
        let env = ProcessInfo.processInfo.environment
        let isTTY = isatty(fd) != 0
        let isDumb = env["TERM"] == "dumb"
        let controls = isTTY && !isDumb

        if let force = env["CLICOLOR_FORCE"], !force.isEmpty, force != "0" {
            return Style(color: true, supportsControlSequences: controls)
        }
        if let noColor = env["NO_COLOR"], !noColor.isEmpty {
            return Style(color: false, supportsControlSequences: controls)
        }
        return Style(color: controls, supportsControlSequences: controls)
    }

    private func wrap(_ code: String, _ text: String) -> String {
        color ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    func bold(_ s: String) -> String { wrap("1", s) }
    func dim(_ s: String) -> String { wrap("2", s) }
    func red(_ s: String) -> String { wrap("31", s) }
    func green(_ s: String) -> String { wrap("32", s) }
    func yellow(_ s: String) -> String { wrap("33", s) }
    func cyan(_ s: String) -> String { wrap("36", s) }
    func boldRed(_ s: String) -> String { wrap("1;31", s) }
    func boldGreen(_ s: String) -> String { wrap("1;32", s) }
}

final class TerminalReporter: ProgressReporter {
    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private let verbose: Bool
    private let style: Style
    private var frameIndex = 0
    private var lastRender: TimeInterval?
    private var lineVisible = false
    private var lastPhase = ""

    init(verbose: Bool, style: Style = Style.forFD(STDERR_FILENO)) {
        self.verbose = verbose
        self.style = style
    }

    private func writeStderr(_ s: String) {
        FileHandle.standardError.write(Data(s.utf8))
    }

    func report(_ event: ProgressEvent, now: TimeInterval) {
        switch event {
        case .submitting:
            spin("Submitting to Skydive…", elapsed: nil, now: now)
        case .submitted(let replyTitle):
            if let replyTitle {
                note("submitted task · reply window \"\(replyTitle)\"")
            } else {
                note("submitted task · waiting for native completion")
            }
        case .awaitingAcceptance(let elapsed):
            spin("Waiting for Skydive to accept…", elapsed: elapsed, now: now)
        case .accepted(let taskId, let elapsed):
            note(String(format: "accepted as task #%lld (%.2fs)", Int64(taskId), elapsed))
        case .running(let taskId, let elapsed):
            spin("Running task #\(taskId)…", elapsed: elapsed, now: now)
        case .taskFinished(let taskId, let stateLabel, let elapsed):
            note(String(format: "task #%lld ended: %@ (%.2fs)", Int64(taskId), stateLabel, elapsed))
        case .awaitingReply(let taskId, let elapsed):
            spin("Task #\(taskId) finished, waiting for reply…", elapsed: elapsed, now: now)
        case .trackingUnavailable(let detail):
            note("native task tracking unavailable (\(detail)); falling back to reply channel")
        case .completed(let elapsed, let taskId):
            let tag = taskId.map { " (task #\($0))" } ?? ""
            succeed(String(format: "Completed in %.1fs%@", elapsed, tag))
        }
    }

    func clear() {
        if style.supportsControlSequences && lineVisible {
            writeStderr("\r\u{1B}[2K")
            lineVisible = false
        }
    }

    private func spin(_ message: String, elapsed: TimeInterval?, now: TimeInterval) {
        if style.supportsControlSequences {
            if let last = lastRender, now - last < 0.08 { return }
            lastRender = now
            let frame = style.cyan(TerminalReporter.frames[frameIndex % TerminalReporter.frames.count])
            frameIndex += 1
            let suffix = elapsed.map { style.dim(String(format: " %.1fs", $0)) } ?? ""
            writeStderr("\r\u{1B}[2K\(frame) \(message)\(suffix)")
            lineVisible = true
        } else if verbose && message != lastPhase {
            lastPhase = message
            let suffix = elapsed.map { String(format: " (%.2fs)", $0) } ?? ""
            writeStderr("\(message)\(suffix)\n")
        }
    }

    private func note(_ message: String) {
        guard verbose else { return }
        clear()
        writeStderr("\(style.dim("·")) \(style.dim(message))\n")
    }

    private func succeed(_ message: String) {
        if style.supportsControlSequences {
            writeStderr("\r\u{1B}[2K\(style.boldGreen("✓")) \(message)\n")
            lineVisible = false
        } else if verbose {
            writeStderr("✓ \(message)\n")
        }
    }
}

enum CLIFormat {
    static let version = "0.3.0"

    private static func sharedOptions(_ s: Style, includeVersion: Bool) -> String {
        var lines = [
            "  \(s.cyan("--timeout")) <sec>   Wait limit after submission in seconds \(s.dim("(default: 120, 1–1800; alias: --wait)"))",
            "  \(s.cyan("--no-reply"))        Run without reply panel; wait for native task completion",
            "  \(s.cyan("--verbose"))         Print lifecycle details to stderr",
            "  \(s.cyan("--allow-active"))    Allow sending while another task is running or voice is listening",
        ]
        if includeVersion {
            lines.append("  \(s.cyan("-V, --version"))     Print version information")
        }
        lines.append("  \(s.cyan("-h, --help"))        Print help")
        return lines.joined(separator: "\n")
    }

    static func help(_ topic: HelpTopic, style s: Style) -> String {
        switch topic {
        case .overview:
            return """
            \(s.bold("skydive")) \(s.dim("v\(version)")) — invoke Skydive Computer Use from the command line

            \(s.bold("USAGE"))
              \(s.cyan("skydive")) [options] [--] <task>
              \(s.cyan("skydive")) [options] -                \(s.dim("read task from stdin (UTF-8)"))
              \(s.cyan("skydive")) \(s.cyan("status"))                     \(s.dim("inspect Skydive UI, tasks, and permissions"))
              \(s.cyan("skydive")) \(s.cyan("help")) [ask|status]          \(s.dim("show help for a command"))

            \(s.bold("OPTIONS"))
            \(sharedOptions(s, includeVersion: true))

            \(s.bold("EXAMPLES"))
              \(s.dim("$")) skydive status
              \(s.dim("$")) skydive 'Open Calculator and compute 48 × 73.'
              \(s.dim("$")) skydive --no-reply 'Tile the two front windows side by side.'
              \(s.dim("$")) printf '%s' "$task" | skydive --timeout 180 -

            \(s.bold("OUTPUT"))
              stdout prints only Skydive's natural-language reply \(s.dim("(empty with --no-reply)")).
              Progress, diagnostics, and errors are written to stderr.
            """

        case .ask:
            return """
            \(s.bold("skydive ask")) — send a natural-language task to Skydive

            \(s.bold("USAGE"))
              \(s.cyan("skydive")) [ask] [options] [--] <task>
              printf '%s' "$task" | \(s.cyan("skydive")) [ask] [options] -

            \(s.bold("OPTIONS"))
            \(sharedOptions(s, includeVersion: false))

            \(s.bold("EXIT CODES"))
              \(s.green("0"))    Completed \(s.dim("(reply received, or native task finished with --no-reply)"))
              \(s.yellow("1"))    Preflight blocked or submission failed \(s.dim("(not running, draft, busy, permissions)"))
              \(s.yellow("2"))    Invalid arguments or task input
              \(s.red("3"))    Submitted, but timed out, cancelled, unaccepted, or finished without reply
              \(s.red("130"))  Interrupted by signal \(s.dim("(Ctrl+C / SIGTERM)"))
            """

        case .status:
            return """
            \(s.bold("skydive status")) — inspect Skydive runtime, tasks, and permissions

            \(s.bold("USAGE"))
              \(s.cyan("skydive status"))

            Read-only diagnostic check of the Skydive app, native task store, launcher
            input, and macOS Accessibility / keyboard event permissions. Never activates
            or modifies Skydive.
            """
        }
    }

    static func status(
        diagnostics: LauncherDiagnostics,
        storeResult: Result<StoreSnapshot, Error>,
        style s: Style
    ) -> (text: String, healthy: Bool) {
        func row(_ dot: String, _ label: String, _ value: String) -> String {
            let padded = label.padding(toLength: 14, withPad: " ", startingAt: 0)
            return "  \(dot) \(s.dim(padded)) \(value)"
        }

        var lines: [String] = [s.bold("Skydive")]
        var healthy = true

        // 1. App
        switch diagnostics.app {
        case .running(let pid):
            lines.append(row(s.green("●"), "App", "running \(s.dim("· pid \(pid)"))"))
        case .notRunning:
            healthy = false
            lines.append(row(s.red("✗"), "App", s.red("not running")))
        case .multipleInstances(let count):
            healthy = false
            lines.append(row(s.yellow("▲"), "App", s.yellow("multiple instances (\(count))")))
        }

        // 2. Native task store
        switch storeResult {
        case .success(let snap):
            if snap.activeTasks.isEmpty {
                var detail = "last #\(snap.maxTaskId)"
                if snap.decodeFailures > 0 { detail += " · \(snap.decodeFailures) decode warning(s)" }
                lines.append(row(s.green("●"), "Tasks", "idle \(s.dim("· \(detail)"))"))
            } else {
                let ids = snap.activeTasks.map { "#\($0.id) (\($0.state.label))" }.joined(separator: ", ")
                lines.append(row(s.yellow("●"), "Tasks", s.yellow("active") + " \(s.dim("· \(ids)"))"))
            }
        case .failure:
            lines.append(row(s.dim("○"), "Tasks", s.dim("unavailable (task store not readable)")))
        }

        // 3. Input
        if let screen = diagnostics.screen {
            let (dot, parts) = describeScreen(screen, style: s)
            lines.append(row(dot, "Input", parts.joined(separator: s.dim(" · "))))
        } else if let err = diagnostics.screenError {
            healthy = false
            lines.append(row(s.yellow("▲"), "Input", s.yellow(err)))
        } else if !diagnostics.accessibilityTrusted {
            healthy = false
            lines.append(row(s.dim("○"), "Input", s.dim("unavailable (needs Accessibility permission)")))
        } else {
            lines.append(row(s.dim("○"), "Input", s.dim("unavailable")))
        }

        // 4. Permissions
        let axBadge = diagnostics.accessibilityTrusted ? s.green("accessibility ✓") : s.red("accessibility ✗")
        let evBadge = diagnostics.canPostEvents ? s.green("events ✓") : s.red("events ✗")
        let permsOK = diagnostics.accessibilityTrusted && diagnostics.canPostEvents
        if !permsOK { healthy = false }
        let permDot = permsOK ? s.green("●") : s.red("✗")
        lines.append(row(permDot, "Permissions", "\(axBadge)  \(evBadge)"))

        return (lines.joined(separator: "\n"), healthy)
    }

    private static func describeScreen(_ screen: LauncherScreen, style s: Style) -> (String, [String]) {
        let dot: String
        var parts: [String] = []

        switch screen.editor {
        case .collapsed:
            dot = s.dim("○")
            parts.append("collapsed")
        case .unavailable:
            dot = s.yellow("▲")
            parts.append(s.yellow("unavailable"))
        case .unreadable:
            dot = s.yellow("▲")
            parts.append(s.yellow("unreadable"))
        case .ready(let info):
            if info.text.isEmpty {
                dot = s.green("●")
                parts.append("empty")
            } else {
                dot = s.yellow("▲")
                parts.append(s.yellow("draft present"))
            }
            parts.append(screen.isFrontmost ? "foreground" : "background")
            parts.append(info.isFocused ? "focused" : "unfocused")
            if !info.isWritable { parts.append(s.yellow("read-only")) }
        }

        if case .ready = screen.editor {
            // already included frontmost/focused
        } else {
            parts.append(screen.isFrontmost ? "foreground" : "background")
        }

        if let voice = screen.voice {
            parts.append("voice: \(voice.label)")
        }
        if screen.slowConnection {
            parts.append(s.yellow("slow connection"))
        }
        return (dot, parts)
    }

    static func error(_ error: SkydiveError, style s: Style) -> String {
        var out = "\(s.boldRed("error[\(error.code)]:")) \(error.message)"
        if let hint = error.hint {
            out += "\n  \(s.dim("hint:")) \(hint)"
        }
        return out
    }
}
