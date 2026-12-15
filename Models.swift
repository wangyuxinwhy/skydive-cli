import Foundation
import CoreGraphics

enum CompletionMode: Equatable {
    case collectReply
    case waitForNativeCompletion
}

enum TaskInput: Equatable {
    case literal(String)
    case standardInput
}

enum HelpTopic: Equatable {
    case overview
    case ask
    case status
}

enum CLICommand: Equatable {
    case version
    case help(HelpTopic)
    case status
    case ask(AskOptions, TaskInput)
}

struct AskOptions: Equatable {
    let mode: CompletionMode
    let timeout: TimeInterval
    let allowActive: Bool
    let verbose: Bool

    static let maxInstructionBytes = 65_536
    static let validTimeoutRange: ClosedRange<TimeInterval> = 1...1800
}

enum CLIParser {
    static func parse(_ args: [String]) throws -> CLICommand {
        guard !args.isEmpty else {
            throw SkydiveError.argument(.missingInstruction)
        }
        if args == ["-V"] || args == ["--version"] {
            return .version
        }
        if let topic = try parseHelp(args) {
            return .help(topic)
        }
        if args == ["status"] {
            return .status
        }

        var cursor = args[...]
        if cursor.first == "ask" {
            cursor = cursor.dropFirst()
        }

        var mode: CompletionMode = .collectReply
        var timeout: TimeInterval = 120.0
        var allowActive = false
        var verbose = false
        var afterDoubleDash = false

        while let arg = cursor.first, !afterDoubleDash, arg.hasPrefix("--") {
            cursor = cursor.dropFirst()
            if arg == "--" {
                afterDoubleDash = true
                break
            }
            switch arg {
            case "--allow-active":
                allowActive = true
            case "--no-reply":
                mode = .waitForNativeCompletion
            case "--verbose":
                verbose = true
            case "--timeout", "--wait":
                let raw = cursor.popFirst()
                guard let raw, let parsed = Double(raw), AskOptions.validTimeoutRange.contains(parsed) else {
                    throw SkydiveError.argument(.invalidTimeout(raw))
                }
                timeout = parsed
            default:
                throw SkydiveError.argument(.unknownOption(arg))
            }
        }

        guard cursor.count == 1, let rawTarget = cursor.first else {
            throw SkydiveError.argument(.missingInstruction)
        }

        let input: TaskInput = (!afterDoubleDash && rawTarget == "-") ? .standardInput : .literal(rawTarget)
        let options = AskOptions(mode: mode, timeout: timeout, allowActive: allowActive, verbose: verbose)
        return .ask(options, input)
    }

    private static func parseHelp(_ args: [String]) throws -> HelpTopic? {
        if args.first == "help" {
            guard args.count <= 2 else {
                throw SkydiveError.argument(.unknownHelpTopic(args.dropFirst().joined(separator: " ")))
            }
            switch args.dropFirst().first {
            case nil, "-h", "--help": return .overview
            case "ask": return .ask
            case "status": return .status
            case let other?: throw SkydiveError.argument(.unknownHelpTopic(other))
            }
        }
        let beforeDash = args.prefix(while: { $0 != "--" })
        if beforeDash.contains("-h") || beforeDash.contains("--help") {
            if args.first == "status" { return .status }
            if args.first == "ask" { return .ask }
            return .overview
        }
        return nil
    }
}

enum TextNormalizer {
    /// Normalize CRLF/CR to LF so paste verification matches macOS text views predictably.
    static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func validateTask(_ raw: String, limitBytes: Int = AskOptions.maxInstructionBytes) throws -> String {
        let normalized = normalizeLineEndings(raw)
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SkydiveError.argument(.emptyInstruction)
        }
        guard !normalized.utf8.contains(0) else {
            throw SkydiveError.argument(.containsNullByte)
        }
        guard normalized.utf8.count <= limitBytes else {
            throw SkydiveError.argument(.instructionTooLarge(limitBytes: limitBytes))
        }
        return normalized
    }
}

// MARK: - Domain Snapshots

struct EditorSnapshot: Equatable {
    let text: String
    let isFocused: Bool
    let isWritable: Bool
}

enum EditorState: Equatable {
    case collapsed
    case unavailable
    case unreadable
    case ready(EditorSnapshot)
}

enum VoiceState: Equatable {
    case idle
    case listening
    case busy(String)
    case unknown(String)

    init(rawValue: String) {
        switch rawValue {
        case "Idle":
            self = .idle
        case "Listening":
            self = .listening
        case "Thinking", "Working", "Responding", "Speaking", "Processing":
            self = .busy(rawValue)
        default:
            self = .unknown(rawValue)
        }
    }

    var label: String {
        switch self {
        case .idle: return "idle"
        case .listening: return "listening"
        case .busy(let raw), .unknown(let raw): return raw.lowercased()
        }
    }
}

struct LauncherScreen: Equatable {
    let editor: EditorState
    let isFrontmost: Bool
    let voice: VoiceState?
    let slowConnection: Bool
    let windowFrame: CGRect?
}

enum NativeTaskState: Equatable {
    case active
    case done(reason: String?)
    case terminal(String)
    case other(String)

    init(state: String, reason: String?) {
        switch state {
        case "done":
            self = .done(reason: reason)
        case "active", "running", "pending", "queued":
            self = .active
        case "cancelled", "canceled", "failed", "error", "aborted":
            self = .terminal(state)
        default:
            self = .other(state)
        }
    }

    var isActive: Bool {
        switch self {
        case .active: return true
        case .done, .terminal, .other: return false
        }
    }

    var label: String {
        switch self {
        case .active: return "active"
        case .done(let reason): return reason.map { "done (\($0))" } ?? "done"
        case .terminal(let s), .other(let s): return s
        }
    }

    var reason: String? {
        if case .done(let r) = self { return r }
        return nil
    }
}

struct SkydiveTask: Equatable {
    let id: Int
    let state: NativeTaskState
    let source: String
    let request: String
    let created: Double?
    let deactivated: Double?

    var isActive: Bool { state.isActive }
}

struct StoreSnapshot: Equatable {
    let maxTaskId: Int
    let activeTasks: [SkydiveTask]
    let decodeFailures: Int
}

struct LauncherDiagnostics {
    enum AppStatus {
        case running(pid: pid_t)
        case notRunning
        case multipleInstances(Int)
    }

    let app: AppStatus
    let accessibilityTrusted: Bool
    let canPostEvents: Bool
    let screen: LauncherScreen?
    let screenError: String?
}

// MARK: - Timing & Progress

struct SubmissionTiming: Equatable {
    var activationTimeout: TimeInterval = 2.0
    var expansionTimeout: TimeInterval = 2.0
    var focusTimeout: TimeInterval = 1.6
    var pasteTimeout: TimeInterval = 1.2
    var pollInterval: TimeInterval = 0.08
}

struct LifecycleTiming: Equatable {
    var acceptanceCheckAfter: TimeInterval = 8.0
    var stuckConfirmationsRequired: Int = 2
    var postDoneGrace: TimeInterval = 8.0
    var replySettleTimeout: TimeInterval = 3.0
    var dbPollInterval: TimeInterval = 0.25
    var uiPollStep: TimeInterval = 0.10
}

enum ProgressEvent: Equatable {
    case submitting
    case submitted(replyTitle: String?)
    case awaitingAcceptance(elapsed: TimeInterval)
    case accepted(taskId: Int, elapsed: TimeInterval)
    case running(taskId: Int, elapsed: TimeInterval)
    case taskFinished(taskId: Int, stateLabel: String, elapsed: TimeInterval)
    case awaitingReply(taskId: Int, elapsed: TimeInterval)
    case trackingUnavailable(detail: String)
    case completed(elapsed: TimeInterval, taskId: Int?)
}

protocol ProgressReporter {
    func report(_ event: ProgressEvent, now: TimeInterval)
    func clear()
}

// MARK: - Core Service Protocols

protocol CancellationToken: AnyObject {
    var isCancelled: Bool { get }
}

extension CancellationToken {
    func checkCancellation() throws {
        if isCancelled { throw SkydiveError.interrupted }
    }
}

struct SubmissionReceipt {
    let taskId: Int?
    let submittedAt: TimeInterval
    let windowFrame: CGRect?
    let isPromptStillInInput: () -> Bool?
}

protocol TaskSubmitter {
    func inspectWindowFrame() -> CGRect?
    func submit(
        prompt: String,
        allowActive: Bool,
        cancellation: CancellationToken,
        beforeCommit: () throws -> Void
    ) throws -> SubmissionReceipt
}

enum TaskStoreError: Error, Equatable {
    case notFound
    case openFailed(Int32)
    case queryFailed(Int32)
}

protocol TaskTracker {
    func snapshot() throws -> StoreSnapshot
    func tasks(after id: Int) throws -> [SkydiveTask]
    func task(id: Int) throws -> SkydiveTask?
}

enum ReplyEvent: Equatable {
    case pending
    case composing
    case replied(String)
    case cancelled
}

protocol ReplyChannel: AnyObject {
    var title: String { get }
    var promptInstructions: String { get }
    var correlationToken: String { get }
    func open() throws
    func poll(timeout: TimeInterval) throws -> ReplyEvent
    func close()
}
