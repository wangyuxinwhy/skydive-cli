import Foundation

struct Style {
    let color: Bool

    static func forFD(_ fd: Int32) -> Style {
        let env = ProcessInfo.processInfo.environment
        if let force = env["CLICOLOR_FORCE"], !force.isEmpty, force != "0" {
            return Style(color: true)
        }
        if let noColor = env["NO_COLOR"], !noColor.isEmpty {
            return Style(color: false)
        }
        if env["TERM"] == "dumb" {
            return Style(color: false)
        }
        return Style(color: isatty(fd) != 0)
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
    func boldCyan(_ s: String) -> String { wrap("1;36", s) }
    func boldYellow(_ s: String) -> String { wrap("1;33", s) }
}

final class Spinner {
    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private let interactive: Bool
    private let verbose: Bool
    private let style: Style
    private var frameIndex = 0
    private var lastRender: TimeInterval = -1e9
    private var lastLineVisible = false
    private var lastLoggedPhase = ""

    init(verbose: Bool, interactive: Bool = isatty(STDERR_FILENO) != 0) {
        self.verbose = verbose
        self.interactive = interactive
        self.style = Style.forFD(STDERR_FILENO)
    }

    private func writeStderr(_ s: String) {
        FileHandle.standardError.write(Data(s.utf8))
    }

    func update(_ message: String, elapsed: TimeInterval? = nil, now: TimeInterval) {
        if interactive {
            guard now - lastRender >= 0.08 else { return }
            lastRender = now
            let frame = style.cyan(Spinner.frames[frameIndex % Spinner.frames.count])
            frameIndex += 1
            let suffix = elapsed.map { style.dim(String(format: " %.1fs", $0)) } ?? ""
            writeStderr("\r\u{1B}[2K\(frame) \(message)\(suffix)")
            lastLineVisible = true
        } else if verbose && message != lastLoggedPhase {
            lastLoggedPhase = message
            let suffix = elapsed.map { String(format: " (%.2fs)", $0) } ?? ""
            writeStderr("\(message)\(suffix)\n")
        }
    }

    func note(_ message: String) {
        guard verbose else { return }
        if interactive && lastLineVisible {
            writeStderr("\r\u{1B}[2K")
            lastLineVisible = false
        }
        writeStderr("\(style.dim("·")) \(style.dim(message))\n")
    }

    func succeed(_ message: String) {
        if interactive {
            writeStderr("\r\u{1B}[2K\(style.boldGreen("✓")) \(message)\n")
            lastLineVisible = false
        } else if verbose {
            writeStderr("✓ \(message)\n")
        }
    }

    func clear() {
        if interactive && lastLineVisible {
            writeStderr("\r\u{1B}[2K")
            lastLineVisible = false
        }
    }
}

enum CLIFormat {
    static let version = "0.2.0"

    static func usage(_ s: Style) -> String {
        """
        \(s.bold("skydive")) \(s.dim("v\(version)")) — invoke Skydive Computer Use from the command line

        \(s.bold("USAGE"))
          \(s.cyan("skydive")) [options] [--] <task>
          \(s.cyan("skydive")) [options] -                \(s.dim("read task from stdin (UTF-8)"))
          \(s.cyan("skydive")) \(s.cyan("status"))                     \(s.dim("inspect Skydive UI, tasks, and permissions"))
          \(s.cyan("skydive")) \(s.cyan("help")) [ask|status]          \(s.dim("show help for a command"))

        \(s.bold("OPTIONS"))
          \(s.cyan("--timeout")) <sec>   Wait limit in seconds \(s.dim("(default: 120, range: 1–1800; alias: --wait)"))
          \(s.cyan("--no-reply"))        Run without reply window; wait for native task completion
          \(s.cyan("--verbose"))         Print lifecycle details to stderr
          \(s.cyan("--allow-active"))    Allow sending while another task or voice session is active
          \(s.cyan("-V, --version"))     Print version information
          \(s.cyan("-h, --help"))        Print help

        \(s.bold("EXAMPLES"))
          \(s.dim("$")) skydive status
          \(s.dim("$")) skydive 'Open Calculator and compute 48 × 73.'
          \(s.dim("$")) skydive --no-reply 'Tile the two front windows side by side.'
          \(s.dim("$")) printf '%s' "$task" | skydive --timeout 180 -

        \(s.bold("OUTPUT"))
          stdout prints only Skydive's natural-language reply \(s.dim("(empty with --no-reply)")).
          Progress, diagnostics, and errors are written to stderr.
        """
    }

    static func askHelp(_ s: Style) -> String {
        """
        \(s.bold("skydive ask")) — send a natural-language task to Skydive

        \(s.bold("USAGE"))
          \(s.cyan("skydive")) [ask] [options] [--] <task>
          printf '%s' "$task" | \(s.cyan("skydive")) [ask] [options] -

        \(s.bold("OPTIONS"))
          \(s.cyan("--timeout")) <sec>   Wait limit in seconds \(s.dim("(default: 120, range: 1–1800; alias: --wait)"))
          \(s.cyan("--no-reply"))        Execute without reply panel; wait for native task completion
          \(s.cyan("--verbose"))         Print lifecycle details to stderr
          \(s.cyan("--allow-active"))    Allow sending while another task or voice session is active
          \(s.cyan("-h, --help"))        Print help

        \(s.bold("EXIT CODES"))
          \(s.green("0"))  Completed \(s.dim("(reply received, or native task finished with --no-reply)"))
          \(s.yellow("1"))  Preflight blocked or submission failed \(s.dim("(not running, draft, busy, permissions)"))
          \(s.yellow("2"))  Invalid arguments or task input
          \(s.red("3"))  Submitted, but timed out, cancelled, unaccepted, or finished without reply
        """
    }

    static func statusHelp(_ s: Style) -> String {
        """
        \(s.bold("skydive status")) — inspect Skydive runtime, tasks, and permissions

        \(s.bold("USAGE"))
          \(s.cyan("skydive status"))

        Read-only check of the Skydive process, launcher input, native task store,
        and macOS Accessibility / event-posting permissions. Does not activate or
        modify Skydive.
        """
    }

    static func status(
        pid: pid_t,
        screen: Screen,
        snapshot: StoreSnapshot?,
        canPostEvents: Bool,
        style s: Style
    ) -> String {
        func row(_ dot: String, _ label: String, _ value: String) -> String {
            let padded = label.padding(toLength: 14, withPad: " ", startingAt: 0)
            return "  \(dot) \(s.dim(padded)) \(value)"
        }

        var lines: [String] = [s.bold("Skydive")]

        // App
        lines.append(row(s.green("●"), "App", "running \(s.dim("· pid \(pid)"))"))

        // Tasks
        if let snap = snapshot {
            if snap.activeTasks.isEmpty {
                lines.append(row(s.green("●"), "Tasks", "idle \(s.dim("· last #\(snap.maxTaskId)"))"))
            } else {
                let ids = snap.activeTasks.map { "#\($0.id) (\($0.state))" }.joined(separator: ", ")
                lines.append(row(s.yellow("●"), "Tasks", s.yellow("active") + " \(s.dim("· \(ids)"))"))
            }
        } else {
            lines.append(row(s.dim("○"), "Tasks", s.dim("unavailable (task store not readable)")))
        }

        // Input
        let fieldText: String
        let inputDot: String
        if screen.editor == nil {
            fieldText = "collapsed"
            inputDot = s.dim("○")
        } else if screen.text == nil {
            fieldText = s.yellow("unreadable")
            inputDot = s.yellow("▲")
        } else if screen.text!.isEmpty {
            fieldText = "empty"
            inputDot = s.green("●")
        } else {
            fieldText = s.yellow("draft present")
            inputDot = s.yellow("▲")
        }
        var inputParts = [fieldText, screen.front ? "foreground" : "background", screen.focused ? "focused" : "unfocused"]
        if screen.editor != nil && !screen.writable { inputParts.append(s.yellow("read-only")) }
        if let voice = screen.voice { inputParts.append("voice: \(voice.lowercased())") }
        if screen.slowConnection { inputParts.append(s.yellow("slow connection")) }
        lines.append(row(inputDot, "Input", inputParts.joined(separator: s.dim(" · "))))

        // Permissions
        let axBadge = s.green("accessibility ✓")
        let evBadge = canPostEvents ? s.green("events ✓") : s.red("events ✗")
        let permDot = canPostEvents ? s.green("●") : s.red("✗")
        lines.append(row(permDot, "Permissions", "\(axBadge)  \(evBadge)"))

        return lines.joined(separator: "\n")
    }

    static func error(reason: String, stage: Stage, isUsage: Bool, style s: Style) -> String {
        let (title, hint): (String, String?)
        if isUsage {
            switch reason {
            case "invalid_help_topic":
                (title, hint) = ("unknown help topic", "try 'skydive help ask' or 'skydive help status'")
            case "invalid_wait":
                (title, hint) = ("invalid --timeout value", "expected a number of seconds between 1 and 1800")
            case "unknown_option":
                (title, hint) = ("unrecognized option", "use '--' before a task that starts with '--'")
            case "invalid_utf8":
                (title, hint) = ("stdin is not valid UTF-8", nil)
            case "invalid_instruction":
                (title, hint) = ("task cannot be empty, contain NUL bytes, or exceed 65,536 bytes", nil)
            default:
                (title, hint) = ("a task string is required", "run 'skydive help' for usage")
            }
        } else {
            switch reason {
            case "not_running":
                (title, hint) = ("Skydive is not running", "launch Skydive first, then re-run")
            case "multiple_instances":
                (title, hint) = ("multiple Skydive instances are running", "keep a single Skydive instance open")
            case "accessibility_not_trusted":
                (title, hint) = ("Accessibility permission is not granted for this terminal", nil)
            case "post_event_access_missing":
                (title, hint) = ("keyboard event posting permission is missing", nil)
            case "send_lock_unavailable":
                (title, hint) = ("another skydive invocation is already running", nil)
            case "active_task_running":
                (title, hint) = ("Skydive is currently running another task", "run 'skydive status' to inspect, or pass --allow-active to override")
            case "voice_listening":
                (title, hint) = ("Skydive voice mode is listening", "pass --allow-active to send anyway")
            case "busy":
                (title, hint) = ("Skydive is busy", "wait for the current operation to finish")
            case "draft_present":
                (title, hint) = ("draft text present in Skydive input", "clear or submit the existing text in Skydive Launcher first")
            case "task_store_unavailable":
                (title, hint) = ("Skydive native task store is not readable", "--no-reply requires the native task store to detect completion")
            case "launcher_missing_or_ambiguous":
                (title, hint) = ("could not locate the Skydive Launcher window", nil)
            case "no_safe_editor_or_expander":
                (title, hint) = ("Skydive input field is unavailable", "open the Skydive Launcher text box and retry")
            case "task_done_without_reply":
                (title, hint) = ("Skydive finished the task without submitting a text reply", "check the desktop or re-run with --no-reply if no text reply is needed")
            case "submission_not_accepted":
                (title, hint) = ("Return was posted but Skydive did not accept the task", "check the Skydive Launcher input field")
            case "cancelled":
                (title, hint) = ("wait cancelled", "Skydive may still be running the task")
            case "reply_timeout", "task_timeout":
                (title, hint) = ("timed out waiting for Skydive", "the task may still be running; inspect the desktop before retrying")
            default:
                switch stage {
                case .checking:
                    (title, hint) = ("preflight failed (\(reason))", "nothing was typed or submitted")
                case .attemptedInput:
                    (title, hint) = ("submission aborted before Return (\(reason))", "check the Skydive Launcher input field")
                case .posted:
                    (title, hint) = ("task submitted but did not complete (\(reason))", "check the desktop before retrying")
                }
            }
        }
        var out = "\(s.boldRed("error:")) \(title)"
        if let hint {
            out += "\n  \(s.dim("hint:")) \(hint)"
        }
        return out
    }
}
