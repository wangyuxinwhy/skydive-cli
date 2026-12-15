import Foundation

enum ArgumentError: Error, Equatable {
    case missingInstruction
    case unknownHelpTopic(String)
    case invalidTimeout(String?)
    case unknownOption(String)
    case invalidUTF8
    case emptyInstruction
    case containsNullByte
    case instructionTooLarge(limitBytes: Int)
}

enum PreflightError: Error, Equatable {
    case skydiveNotRunning
    case multipleInstances
    case accessibilityNotTrusted
    case postEventAccessMissing
    case lockUnavailable
    case taskStoreUnavailable
    case activeTaskRunning([Int])
    case voiceBusy(String)
    case voiceListening
}

enum SubmissionError: Error, Equatable {
    case windowsUnavailable
    case launcherMissingOrAmbiguous
    case unexpectedUITree(detail: String)
    case multipleEditors
    case multipleExpandButtons
    case editorUnavailable
    case editorUnreadable
    case editorNotWritable
    case draftPresent
    case activationFailed
    case notFrontmost
    case expandFailed
    case focusFailed
    case focusUnconfirmed
    case targetChanged(detail: String)
    case pasteboardWriteFailed
    case eventCreationFailed
    case insertFailed
    case inputMismatch
    case returnFailed
}

enum ExecutionError: Error, Equatable {
    case replyChannelOpenFailed(String)
    case replyChannelFailed(String)
    case submissionNotAccepted
    case taskDoneWithoutReply(taskId: Int, reason: String?)
    case trackingLost(taskId: Int)
    case cancelled
    case timedOut(mode: CompletionMode)
}

enum SkydiveError: Error, Equatable {
    case argument(ArgumentError)
    case preflight(PreflightError)
    case submission(SubmissionError)
    case execution(ExecutionError)
    case interrupted

    var exitCode: Int32 {
        switch self {
        case .argument: return 2
        case .preflight, .submission: return 1
        case .execution: return 3
        case .interrupted: return 130
        }
    }

    var code: String {
        switch self {
        case .argument(let e):
            switch e {
            case .missingInstruction: return "missing_instruction"
            case .unknownHelpTopic: return "invalid_help_topic"
            case .invalidTimeout: return "invalid_timeout"
            case .unknownOption: return "unknown_option"
            case .invalidUTF8: return "invalid_utf8"
            case .emptyInstruction: return "empty_instruction"
            case .containsNullByte: return "invalid_instruction"
            case .instructionTooLarge: return "instruction_too_large"
            }
        case .preflight(let e):
            switch e {
            case .skydiveNotRunning: return "not_running"
            case .multipleInstances: return "multiple_instances"
            case .accessibilityNotTrusted: return "accessibility_not_trusted"
            case .postEventAccessMissing: return "post_event_access_missing"
            case .lockUnavailable: return "send_lock_unavailable"
            case .taskStoreUnavailable: return "task_store_unavailable"
            case .activeTaskRunning: return "active_task_running"
            case .voiceBusy: return "voice_busy"
            case .voiceListening: return "voice_listening"
            }
        case .submission(let e):
            switch e {
            case .windowsUnavailable: return "windows_unavailable"
            case .launcherMissingOrAmbiguous: return "launcher_missing_or_ambiguous"
            case .unexpectedUITree: return "unexpected_ui_tree"
            case .multipleEditors: return "multiple_editors"
            case .multipleExpandButtons: return "multiple_expand_buttons"
            case .editorUnavailable: return "editor_unavailable"
            case .editorUnreadable: return "editor_unreadable"
            case .editorNotWritable: return "editor_not_writable"
            case .draftPresent: return "draft_present"
            case .activationFailed: return "activation_failed"
            case .notFrontmost: return "not_frontmost"
            case .expandFailed: return "expand_failed"
            case .focusFailed: return "focus_failed"
            case .focusUnconfirmed: return "focus_unconfirmed"
            case .targetChanged: return "target_changed"
            case .pasteboardWriteFailed: return "pasteboard_write_failed"
            case .eventCreationFailed: return "event_creation_failed"
            case .insertFailed: return "insert_failed"
            case .inputMismatch: return "input_mismatch"
            case .returnFailed: return "return_failed"
            }
        case .execution(let e):
            switch e {
            case .replyChannelOpenFailed: return "reply_channel_open_failed"
            case .replyChannelFailed: return "reply_channel_failed"
            case .submissionNotAccepted: return "submission_not_accepted"
            case .taskDoneWithoutReply: return "task_done_without_reply"
            case .trackingLost: return "tracking_lost"
            case .cancelled: return "cancelled"
            case .timedOut(let mode): return mode == .waitForNativeCompletion ? "task_timeout" : "reply_timeout"
            }
        case .interrupted:
            return "interrupted"
        }
    }

    var message: String {
        switch self {
        case .argument(let e):
            switch e {
            case .missingInstruction: return "a task string is required"
            case .unknownHelpTopic(let topic): return "unknown help topic '\(topic)'"
            case .invalidTimeout(let raw): return "invalid --timeout value\(raw.map { " '\($0)'" } ?? "")"
            case .unknownOption(let opt): return "unrecognized option '\(opt)'"
            case .invalidUTF8: return "stdin is not valid UTF-8"
            case .emptyInstruction: return "task cannot be empty"
            case .containsNullByte: return "task cannot contain NUL bytes"
            case .instructionTooLarge(let limit): return "task exceeds maximum size of \(limit) bytes"
            }
        case .preflight(let e):
            switch e {
            case .skydiveNotRunning: return "Skydive is not running"
            case .multipleInstances: return "multiple Skydive instances are running"
            case .accessibilityNotTrusted: return "Accessibility permission is not granted for this terminal"
            case .postEventAccessMissing: return "keyboard event posting permission is missing"
            case .lockUnavailable: return "another skydive invocation is already running"
            case .taskStoreUnavailable: return "Skydive native task store is not readable"
            case .activeTaskRunning(let ids):
                let list = ids.map { "#\($0)" }.joined(separator: ", ")
                return "Skydive is currently running another task (\(list))"
            case .voiceBusy(let state): return "Skydive voice mode is busy (\(state))"
            case .voiceListening: return "Skydive voice mode is listening"
            }
        case .submission(let e):
            switch e {
            case .windowsUnavailable: return "could not inspect Skydive windows"
            case .launcherMissingOrAmbiguous: return "could not locate the Skydive Launcher window"
            case .unexpectedUITree(let detail): return "unexpected Skydive UI hierarchy (\(detail))"
            case .multipleEditors: return "found multiple text inputs in Skydive Launcher"
            case .multipleExpandButtons: return "found multiple expand controls in Skydive Launcher"
            case .editorUnavailable: return "Skydive input field is unavailable"
            case .editorUnreadable: return "Skydive input field is not readable"
            case .editorNotWritable: return "Skydive input field is not writable"
            case .draftPresent: return "draft text present in Skydive input"
            case .activationFailed: return "failed to activate Skydive"
            case .notFrontmost: return "Skydive did not come to the foreground"
            case .expandFailed: return "failed to expand Skydive input"
            case .focusFailed: return "failed to focus Skydive input"
            case .focusUnconfirmed: return "could not confirm focus on Skydive input"
            case .targetChanged(let detail): return "focus or window changed during submission (\(detail))"
            case .pasteboardWriteFailed: return "failed to write task text to clipboard"
            case .eventCreationFailed: return "failed to create keyboard event"
            case .insertFailed: return "pasted text did not appear in Skydive input"
            case .inputMismatch: return "Skydive input changed before submitting"
            case .returnFailed: return "could not post Return key to Skydive"
            }
        case .execution(let e):
            switch e {
            case .replyChannelOpenFailed(let detail): return "failed to open reply channel (\(detail))"
            case .replyChannelFailed(let detail): return "reply channel failed (\(detail))"
            case .submissionNotAccepted: return "could not confirm Skydive accepted the task (text remains in input)"
            case .taskDoneWithoutReply(let id, let reason):
                let suffix = reason.map { " (\($0))" } ?? ""
                return "Skydive finished task #\(id)\(suffix) without submitting a text reply"
            case .trackingLost(let id): return "lost access to Skydive native task store while tracking task #\(id)"
            case .cancelled: return "wait cancelled"
            case .timedOut: return "timed out waiting for Skydive"
            }
        case .interrupted:
            return "interrupted by signal"
        }
    }

    var hint: String? {
        switch self {
        case .argument(let e):
            switch e {
            case .missingInstruction: return "run 'skydive help' for usage"
            case .unknownHelpTopic: return "try 'skydive help ask' or 'skydive help status'"
            case .invalidTimeout: return "expected a number of seconds between 1 and 1800"
            case .unknownOption: return "use '--' before a task that starts with '--'"
            default: return nil
            }
        case .preflight(let e):
            switch e {
            case .skydiveNotRunning: return "launch Skydive first, then re-run"
            case .multipleInstances: return "keep a single Skydive instance open"
            case .taskStoreUnavailable: return "--no-reply requires the native task store to detect completion"
            case .activeTaskRunning: return "run 'skydive status' to inspect, or pass --allow-active to override"
            case .voiceListening: return "pass --allow-active to send while voice mode is listening"
            case .voiceBusy: return "wait for Skydive to finish speaking or processing"
            default: return nil
            }
        case .submission(let e):
            switch e {
            case .draftPresent: return "clear or submit the existing text in Skydive Launcher first"
            case .editorUnavailable: return "open the Skydive Launcher text box and retry"
            case .insertFailed, .inputMismatch, .targetChanged, .returnFailed:
                return "check Skydive Launcher input; nothing was intentionally overwritten"
            default: return nil
            }
        case .execution(let e):
            switch e {
            case .submissionNotAccepted: return "check the Skydive Launcher input field"
            case .taskDoneWithoutReply: return "check the desktop, or use --no-reply when no text reply is needed"
            case .trackingLost: return "check the desktop before retrying"
            case .cancelled: return "Skydive may still be running the task"
            case .timedOut: return "the task may still be running; inspect the desktop before retrying"
            default: return nil
            }
        case .interrupted:
            return "if already submitted, Skydive may still be running the task"
        }
    }
}
