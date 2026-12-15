import Cocoa

private enum LauncherUISchema {
    static let bundleIdentifier = "com.openai.sky.dive"
    static let windowTitle = "Skydive Launcher"
    static let expandButtonDescription = "Expand voice input"
    static let slowConnectionDescription = "Dismiss Slow connection"
    static let knownVoiceValues: Set<String> = [
        "Idle", "Listening", "Thinking", "Working", "Responding", "Speaking", "Processing"
    ]
    static let maxNodes = 160
    static let maxDepth = 10
    static let messagingTimeout: Float = 0.8
}

// MARK: - Clipboard Transaction

private struct PasteboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    static func capture(from pasteboard: NSPasteboard) -> PasteboardSnapshot {
        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var representations: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    representations[type] = data
                }
            }
            if !representations.isEmpty {
                captured.append(representations)
            }
        }
        return PasteboardSnapshot(items: captured)
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored: [NSPasteboardItem] = items.map { representations in
            let item = NSPasteboardItem()
            for (type, data) in representations {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}

enum TemporaryPasteboard {
    /// Temporarily places `text` on the general pasteboard, runs `body`, and restores
    /// the prior contents only if no external app modified the clipboard in the meantime.
    static func withText<T>(_ text: String, perform body: () throws -> T) throws -> T {
        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            snapshot.restore(to: pasteboard)
            throw SkydiveError.submission(.pasteboardWriteFailed)
        }
        let ownedChangeCount = pasteboard.changeCount
        defer {
            if pasteboard.changeCount == ownedChangeCount {
                snapshot.restore(to: pasteboard)
            }
        }
        return try body()
    }
}

// MARK: - Low-Level Accessibility Protocol

struct AXLauncherSnapshot {
    let window: AXUIElement
    let expandButton: AXUIElement?
    let editor: AXUIElement?
    let screen: LauncherScreen
}

protocol LauncherUI {
    func read() throws -> AXLauncherSnapshot
    func activate() throws
    func expand(_ button: AXUIElement) throws
    func focus(_ editor: AXUIElement) throws
    func paste(_ text: String, into editor: AXUIElement, timeout: TimeInterval) throws
    func pressReturn(on editor: AXUIElement, expected: String) throws
    func clearExact(_ expected: String, from editor: AXUIElement)
    func pause(_ interval: TimeInterval)
}

// MARK: - macOS Accessibility Implementation

private func axAttr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

private func axRect(_ element: AXUIElement) -> CGRect? {
    guard let value = axAttr(element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue(value as! AXValue, .cgRect, &rect),
          rect.origin.x.isFinite, rect.origin.y.isFinite,
          rect.size.width > 0, rect.size.height > 0 else { return nil }
    return rect
}

private func axMatches(_ element: AXUIElement, _ attribute: String, _ target: AXUIElement) -> Bool {
    guard let current = axAttr(element, attribute) else { return false }
    return CFEqual(current, target)
}

private func postHIDKey(_ keyCode: CGKeyCode, flags: CGEventFlags = []) throws {
    let source = CGEventSource(stateID: .hidSystemState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
        throw SkydiveError.submission(.eventCreationFailed)
    }
    down.flags = flags
    up.flags = flags
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
}

final class MacLauncherUI: LauncherUI {
    let process: NSRunningApplication
    private let axApp: AXUIElement

    init() throws {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: LauncherUISchema.bundleIdentifier)
        if apps.isEmpty { throw SkydiveError.preflight(.skydiveNotRunning) }
        if apps.count > 1 { throw SkydiveError.preflight(.multipleInstances) }
        guard AXIsProcessTrusted() else { throw SkydiveError.preflight(.accessibilityNotTrusted) }

        self.process = apps[0]
        self.axApp = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, LauncherUISchema.messagingTimeout)
    }

    static func diagnose() -> LauncherDiagnostics {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: LauncherUISchema.bundleIdentifier)
        let appStatus: LauncherDiagnostics.AppStatus
        if apps.isEmpty {
            appStatus = .notRunning
        } else if apps.count > 1 {
            appStatus = .multipleInstances(apps.count)
        } else {
            appStatus = .running(pid: apps[0].processIdentifier)
        }

        let axTrusted = AXIsProcessTrusted()
        let canPost = CGPreflightPostEventAccess()

        guard case .running = appStatus, axTrusted else {
            return LauncherDiagnostics(
                app: appStatus,
                accessibilityTrusted: axTrusted,
                canPostEvents: canPost,
                screen: nil,
                screenError: nil
            )
        }

        do {
            let ui = try MacLauncherUI()
            let snapshot = try ui.read()
            return LauncherDiagnostics(
                app: appStatus,
                accessibilityTrusted: axTrusted,
                canPostEvents: canPost,
                screen: snapshot.screen,
                screenError: nil
            )
        } catch let err as SkydiveError {
            return LauncherDiagnostics(
                app: appStatus,
                accessibilityTrusted: axTrusted,
                canPostEvents: canPost,
                screen: nil,
                screenError: err.message
            )
        } catch {
            return LauncherDiagnostics(
                app: appStatus,
                accessibilityTrusted: axTrusted,
                canPostEvents: canPost,
                screen: nil,
                screenError: "\(error)"
            )
        }
    }

    func read() throws -> AXLauncherSnapshot {
        guard !process.isTerminated,
              let windows = axAttr(axApp, "AXWindows") as? [AXUIElement] else {
            throw SkydiveError.submission(.windowsUnavailable)
        }
        let launchers = windows.filter { axAttr($0, "AXTitle") as? String == LauncherUISchema.windowTitle }
        guard launchers.count == 1 else {
            throw SkydiveError.submission(.launcherMissingOrAmbiguous)
        }
        let window = launchers[0]
        let frame = axRect(window)

        var editorElement: AXUIElement?
        var expandButton: AXUIElement?
        var voiceState: VoiceState?
        var slowConnection = false
        var visitedCount = 0

        func traverse(_ node: AXUIElement, path: [String], inFirstGroup: Bool) throws {
            visitedCount += 1
            guard visitedCount <= LauncherUISchema.maxNodes else {
                throw SkydiveError.submission(.unexpectedUITree(detail: "exceeded \(LauncherUISchema.maxNodes) nodes"))
            }
            guard path.count < LauncherUISchema.maxDepth else {
                throw SkydiveError.submission(.unexpectedUITree(detail: "exceeded depth \(LauncherUISchema.maxDepth)"))
            }
            guard let role = axAttr(node, "AXRole") as? String else {
                throw SkydiveError.submission(.unexpectedUITree(detail: "missing AXRole"))
            }

            switch role {
            case "AXTextArea":
                guard editorElement == nil else {
                    throw SkydiveError.submission(.multipleEditors)
                }
                editorElement = node

            case "AXButton":
                let description = axAttr(node, "AXDescription") as? String
                if description == LauncherUISchema.slowConnectionDescription {
                    slowConnection = true
                }
                if inFirstGroup,
                   path == ["AXWindow", "AXGroup", "AXGroup"],
                   description == LauncherUISchema.expandButtonDescription,
                   axAttr(node, "AXEnabled") as? Bool == true {
                    guard expandButton == nil else {
                        throw SkydiveError.submission(.multipleExpandButtons)
                    }
                    expandButton = node
                }
                if let value = axAttr(node, "AXValue") as? String, !value.isEmpty,
                   LauncherUISchema.knownVoiceValues.contains(value) || description == "Speak to Skydive" {
                    voiceState = VoiceState(rawValue: value)
                }

            case "AXStaticText", "AXUnknown", "AXScrollBar":
                break

            default:
                guard let children = axAttr(node, "AXChildren") as? [AXUIElement] else {
                    throw SkydiveError.submission(.unexpectedUITree(detail: "children unreadable for \(role)"))
                }
                for (index, child) in children.enumerated() {
                    let stillFirst = inFirstGroup && (path.count != 1 || index == 0)
                    try traverse(child, path: path + [role], inFirstGroup: stillFirst)
                }
            }
        }

        try traverse(window, path: [], inFirstGroup: true)

        let editorState: EditorState
        if let editorElement {
            if let text = axAttr(editorElement, "AXValue") as? String {
                var settable: DarwinBoolean = false
                let writable = AXUIElementIsAttributeSettable(editorElement, "AXSelectedText" as CFString, &settable) == .success
                    && settable.boolValue
                let focused = axAttr(editorElement, "AXFocused") as? Bool == true
                    && axMatches(axApp, "AXFocusedWindow", window)
                    && axMatches(axApp, "AXFocusedUIElement", editorElement)
                editorState = .ready(EditorSnapshot(text: text, isFocused: focused, isWritable: writable))
            } else {
                editorState = .unreadable
            }
        } else if expandButton != nil {
            editorState = .collapsed
        } else {
            editorState = .unavailable
        }

        let frontmost = axAttr(axApp, "AXFrontmost") as? Bool == true && process.isActive
        let screen = LauncherScreen(
            editor: editorState,
            isFrontmost: frontmost,
            voice: voiceState,
            slowConnection: slowConnection,
            windowFrame: frame
        )
        return AXLauncherSnapshot(
            window: window,
            expandButton: expandButton,
            editor: editorElement,
            screen: screen
        )
    }

    func activate() throws {
        guard !process.isTerminated, process.activate(options: []) else {
            throw SkydiveError.submission(.activationFailed)
        }
    }

    func expand(_ button: AXUIElement) throws {
        guard AXUIElementPerformAction(button, "AXPress" as CFString) == .success else {
            throw SkydiveError.submission(.expandFailed)
        }
    }

    func focus(_ editor: AXUIElement) throws {
        guard AXUIElementSetAttributeValue(editor, "AXFocused" as CFString, kCFBooleanTrue) == .success else {
            throw SkydiveError.submission(.focusFailed)
        }
    }

    func paste(_ text: String, into editor: AXUIElement, timeout: TimeInterval) throws {
        guard axAttr(editor, "AXValue") as? String == "",
              axMatches(axApp, "AXFocusedUIElement", editor),
              axAttr(editor, "AXFocused") as? Bool == true,
              axAttr(axApp, "AXFrontmost") as? Bool == true,
              process.isActive else {
            throw SkydiveError.submission(.targetChanged(detail: "focus or content changed before paste"))
        }

        try TemporaryPasteboard.withText(text) {
            try postHIDKey(9, flags: .maskCommand) // Cmd+V
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                if let current = axAttr(editor, "AXValue") as? String {
                    let normalized = TextNormalizer.normalizeLineEndings(current)
                    if normalized.utf8.elementsEqual(text.utf8) {
                        return
                    }
                }
            }
            throw SkydiveError.submission(.insertFailed)
        }
    }

    func pressReturn(on editor: AXUIElement, expected: String) throws {
        guard let rawText = axAttr(editor, "AXValue") as? String else {
            throw SkydiveError.submission(.editorUnreadable)
        }
        let normalized = TextNormalizer.normalizeLineEndings(rawText)
        guard normalized.utf8.elementsEqual(expected.utf8) else {
            throw SkydiveError.submission(.inputMismatch)
        }
        guard axMatches(axApp, "AXFocusedUIElement", editor),
              axAttr(editor, "AXFocused") as? Bool == true,
              axAttr(axApp, "AXFrontmost") as? Bool == true,
              !process.isTerminated,
              process.isActive else {
            throw SkydiveError.submission(.returnFailed)
        }
        try postHIDKey(36) // Return
    }

    func clearExact(_ expected: String, from editor: AXUIElement) {
        guard let current = axAttr(editor, "AXValue") as? String else { return }
        let normalized = TextNormalizer.normalizeLineEndings(current)
        guard normalized.utf8.elementsEqual(expected.utf8) else { return }
        _ = AXUIElementSetAttributeValue(editor, "AXValue" as CFString, "" as CFString)
    }

    func pause(_ interval: TimeInterval) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: interval))
    }
}

// MARK: - Domain TaskSubmitter (AX-backed)

final class AXTaskSubmitter: TaskSubmitter {
    private let ui: LauncherUI
    private let timing: SubmissionTiming
    private let clock: () -> TimeInterval

    init(
        ui: LauncherUI,
        timing: SubmissionTiming = SubmissionTiming(),
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.ui = ui
        self.timing = timing
        self.clock = clock
    }

    func inspectWindowFrame() -> CGRect? {
        try? ui.read().screen.windowFrame
    }

    func submit(
        prompt: String,
        allowActive: Bool,
        cancellation: CancellationToken,
        beforeCommit: () throws -> Void
    ) throws -> SubmissionReceipt {
        try cancellation.checkCancellation()
        let initial = try ui.read()
        try validateSafety(initial, expectedWindow: initial.window, expectedText: "", allowActive: allowActive)

        guard initial.editor != nil || initial.expandButton != nil else {
            throw SkydiveError.submission(.editorUnavailable)
        }

        // 1. Bring Skydive to foreground
        var current = try ensureFrontmost(initial, expectedWindow: initial.window, allowActive: allowActive, cancellation: cancellation)

        // 2. Expand voice-collapsed input if needed
        if current.editor == nil {
            current = try expandEditor(current, initial: initial, allowActive: allowActive, cancellation: cancellation)
        }

        guard let editor = current.editor,
              initial.editor == nil || CFEqual(editor, initial.editor!) else {
            throw SkydiveError.submission(.targetChanged(detail: "editor missing or replaced"))
        }

        // 3. Focus input field
        current = try ensureFocused(current, editor: editor, expectedWindow: initial.window, allowActive: allowActive, cancellation: cancellation)

        // 4. Paste text, invoke pre-commit hook (baseline + reply panel), then post Return.
        // Any error after starting paste attempts exact cleanup of only our inserted prompt.
        do {
            try cancellation.checkCancellation()
            try ui.paste(prompt, into: editor, timeout: timing.pasteTimeout)
            try beforeCommit()
            ui.pause(timing.pollInterval)
            try cancellation.checkCancellation()

            let verify = try ui.read()
            try validateSafety(verify, expectedWindow: initial.window, expectedText: prompt, allowActive: allowActive)
            guard let verifyEditor = verify.editor, CFEqual(verifyEditor, editor),
                  verify.screen.isFrontmost,
                  case .ready(let snap) = verify.screen.editor, snap.isFocused else {
                throw SkydiveError.submission(.targetChanged(detail: "lost focus before Return"))
            }

            try ui.pressReturn(on: editor, expected: prompt)
        } catch {
            ui.clearExact(prompt, from: editor)
            throw error
        }

        let submittedAt = clock()
        let checkPromptStillPresent: () -> Bool? = { [ui] in
            guard let after = try? ui.read(),
                  let afterEditor = after.editor, CFEqual(afterEditor, editor),
                  case .ready(let snap) = after.screen.editor else {
                return nil
            }
            let normalized = TextNormalizer.normalizeLineEndings(snap.text)
            return normalized.utf8.elementsEqual(prompt.utf8)
        }

        return SubmissionReceipt(
            taskId: nil,
            submittedAt: submittedAt,
            windowFrame: current.screen.windowFrame,
            isPromptStillInInput: checkPromptStillPresent
        )
    }

    private func validateSafety(
        _ snapshot: AXLauncherSnapshot,
        expectedWindow: AXUIElement,
        expectedText: String,
        allowActive: Bool
    ) throws {
        guard CFEqual(snapshot.window, expectedWindow) else {
            throw SkydiveError.submission(.targetChanged(detail: "launcher window changed"))
        }

        switch snapshot.screen.editor {
        case .collapsed, .unavailable:
            break
        case .unreadable:
            throw SkydiveError.submission(.editorUnreadable)
        case .ready(let editor):
            guard editor.isWritable else {
                throw SkydiveError.submission(.editorNotWritable)
            }
            let normalized = TextNormalizer.normalizeLineEndings(editor.text)
            guard normalized.utf8.elementsEqual(expectedText.utf8) else {
                throw SkydiveError.submission(expectedText.isEmpty ? .draftPresent : .inputMismatch)
            }
        }

        if let voice = snapshot.screen.voice {
            switch voice {
            case .idle:
                break
            case .listening:
                if !allowActive { throw SkydiveError.preflight(.voiceListening) }
            case .busy(let raw), .unknown(let raw):
                throw SkydiveError.preflight(.voiceBusy(raw))
            }
        }
    }

    private func ensureFrontmost(
        _ snapshot: AXLauncherSnapshot,
        expectedWindow: AXUIElement,
        allowActive: Bool,
        cancellation: CancellationToken
    ) throws -> AXLauncherSnapshot {
        if snapshot.screen.isFrontmost { return snapshot }
        try ui.activate()
        let deadline = clock() + timing.activationTimeout
        var latest = snapshot
        while clock() < deadline {
            try cancellation.checkCancellation()
            ui.pause(timing.pollInterval)
            latest = try ui.read()
            try validateSafety(latest, expectedWindow: expectedWindow, expectedText: "", allowActive: allowActive)
            if latest.screen.isFrontmost { return latest }
        }
        throw SkydiveError.submission(.notFrontmost)
    }

    private func expandEditor(
        _ snapshot: AXLauncherSnapshot,
        initial: AXLauncherSnapshot,
        allowActive: Bool,
        cancellation: CancellationToken
    ) throws -> AXLauncherSnapshot {
        guard initial.editor == nil,
              let button = snapshot.expandButton,
              let initialButton = initial.expandButton,
              CFEqual(button, initialButton) else {
            throw SkydiveError.submission(.targetChanged(detail: "expand button changed"))
        }
        try ui.expand(button)
        let deadline = clock() + timing.expansionTimeout
        var latest = snapshot
        while clock() < deadline {
            try cancellation.checkCancellation()
            ui.pause(timing.pollInterval)
            latest = try ui.read()
            try validateSafety(latest, expectedWindow: initial.window, expectedText: "", allowActive: allowActive)
            guard latest.screen.isFrontmost else {
                throw SkydiveError.submission(.targetChanged(detail: "lost foreground during expand"))
            }
            if latest.editor != nil { return latest }
        }
        throw SkydiveError.submission(.editorUnavailable)
    }

    private func ensureFocused(
        _ snapshot: AXLauncherSnapshot,
        editor: AXUIElement,
        expectedWindow: AXUIElement,
        allowActive: Bool,
        cancellation: CancellationToken
    ) throws -> AXLauncherSnapshot {
        if case .ready(let info) = snapshot.screen.editor, info.isFocused {
            return snapshot
        }
        try ui.focus(editor)
        let deadline = clock() + timing.focusTimeout
        var latest = snapshot
        while clock() < deadline {
            try cancellation.checkCancellation()
            ui.pause(timing.pollInterval)
            latest = try ui.read()
            try validateSafety(latest, expectedWindow: expectedWindow, expectedText: "", allowActive: allowActive)
            guard latest.screen.isFrontmost,
                  let currentEditor = latest.editor, CFEqual(currentEditor, editor) else {
                throw SkydiveError.submission(.targetChanged(detail: "target changed while focusing"))
            }
            if case .ready(let info) = latest.screen.editor, info.isFocused {
                return latest
            }
        }
        throw SkydiveError.submission(.focusUnconfirmed)
    }
}
