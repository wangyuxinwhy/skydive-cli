import Cocoa

/// Reads UTF-8 stdin in bounded chunks so accidental huge streams fail fast instead of consuming RAM.
func readBoundedStdin(limitBytes: Int = AskOptions.maxInstructionBytes) throws -> String {
    var buffer = Data()
    let handle = FileHandle.standardInput
    let chunkSize = 4096

    while true {
        let remaining = (limitBytes + 1) - buffer.count
        let toRead = min(chunkSize, max(1, remaining))
        let chunk = handle.readData(ofLength: toRead)
        if chunk.isEmpty { break }
        buffer.append(chunk)
        if buffer.count > limitBytes {
            throw SkydiveError.argument(.instructionTooLarge(limitBytes: limitBytes))
        }
    }

    guard var text = String(data: buffer, encoding: .utf8) else {
        throw SkydiveError.argument(.invalidUTF8)
    }
    // Strip at most one trailing shell newline so `echo` / heredocs work cleanly without stripping intentional formatting.
    if text.hasSuffix("\r\n") {
        text.removeLast(2)
    } else if text.hasSuffix("\n") {
        text.removeLast()
    }
    return text
}

private func writeStderrLine(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private func withExclusiveBinaryLock<T>(_ body: () throws -> T) throws -> T {
    guard let path = Bundle.main.executablePath else {
        throw SkydiveError.preflight(.lockUnavailable)
    }
    let fd = open(path, O_RDONLY)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        if fd >= 0 { close(fd) }
        throw SkydiveError.preflight(.lockUnavailable)
    }
    defer { close(fd) }
    return try body()
}

#if TESTS
runTests()
#else
let args = Array(CommandLine.arguments.dropFirst())
let outStyle = Style.forFD(STDOUT_FILENO)
let errStyle = Style.forFD(STDERR_FILENO)
var activeReporter: ProgressReporter?

do {
    if args.isEmpty {
        writeStderrLine(CLIFormat.help(.overview, style: errStyle))
        exit(2)
    }

    let command = try CLIParser.parse(args)
    switch command {
    case .version:
        print("skydive \(CLIFormat.version)")
        exit(0)

    case .help(let topic):
        print(CLIFormat.help(topic, style: outStyle))
        exit(0)

    case .status:
        let diagnostics = MacLauncherUI.diagnose()
        let store = SQLiteTaskStore()
        let storeResult = Result { try store.snapshot() }
        let rendered = CLIFormat.status(diagnostics: diagnostics, storeResult: storeResult, style: outStyle)
        print(rendered.text)
        exit(rendered.healthy ? 0 : 1)

    case .ask(let options, let input):
        let rawText: String
        switch input {
        case .literal(let s): rawText = s
        case .standardInput: rawText = try readBoundedStdin()
        }
        let taskText = try TextNormalizer.validateTask(rawText)

        let reply = try withExclusiveBinaryLock {
            guard CGPreflightPostEventAccess() else {
                throw SkydiveError.preflight(.postEventAccessMissing)
            }
            let launcherUI = try MacLauncherUI()
            let submitter = AXTaskSubmitter(ui: launcherUI)
            let store = SQLiteTaskStore()

            let cancellation = SignalCancellation()
            cancellation.install()
            defer { cancellation.uninstall() }

            let reporter = TerminalReporter(verbose: options.verbose, style: errStyle)
            activeReporter = reporter

            let coordinator = AskCoordinator(
                submitter: submitter,
                store: store,
                makeReplyChannel: { frame in ReplyPanelChannel(nearAXFrame: frame) }
            )
            return try coordinator.run(
                task: taskText,
                options: options,
                cancellation: cancellation,
                reporter: reporter
            )
        }

        if options.mode == .collectReply {
            print(reply, terminator: reply.hasSuffix("\n") ? "" : "\n")
        }
        exit(0)
    }
} catch let err as SkydiveError {
    activeReporter?.clear()
    writeStderrLine(CLIFormat.error(err, style: errStyle))
    exit(err.exitCode)
} catch {
    activeReporter?.clear()
    writeStderrLine("\(errStyle.boldRed("error[unexpected_error]:")) \(error)")
    exit(1)
}
#endif
