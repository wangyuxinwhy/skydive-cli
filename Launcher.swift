import Cocoa

struct Failure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

struct Screen {
    let window: AXUIElement
    var frame: CGRect?
    var expandButton: AXUIElement?
    var editor: AXUIElement?
    var text: String?
    var front = false
    var focused = false
    var writable = false
    var voice: String?
    var slowConnection = false

    // Voice states other than Idle indicate an active voice interaction.
    var voiceBusy: Bool {
        guard let v = voice else { return false }
        return v != "Idle" && v != "Listening"
    }
    var voiceListening: Bool { voice == "Listening" }

    var summary: String {
        let field = editor == nil ? "collapsed" : text == nil ? "unreadable" : text!.isEmpty ? "empty" : "draft present"
        var parts = [field, front ? "foreground" : "background", focused ? "focused" : "unfocused"]
        if editor != nil && !writable { parts.append("read-only") }
        if let voice { parts.append("voice: \(voice.lowercased())") }
        if slowConnection { parts.append("slow connection") }
        return parts.joined(separator: " · ")
    }
}

protocol Launcher {
    func read() throws -> Screen
    func activate() throws
    func expand(_ button: AXUIElement) throws
    func focus(_ editor: AXUIElement) throws
    func insert(_ text: String, into editor: AXUIElement) throws
    func enter(_ editor: AXUIElement, expected: String) throws
    func clearExact(_ expected: String, from editor: AXUIElement)
    func pause()
}

private func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success else { return nil }
    return value
}

private func axRect(_ e: AXUIElement) -> CGRect? {
    guard let val = attr(e, "AXFrame"), CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue(val as! AXValue, .cgRect, &rect),
          rect.origin.x.isFinite, rect.origin.y.isFinite,
          rect.size.width > 0, rect.size.height > 0 else { return nil }
    return rect
}

private func matches(_ e: AXUIElement, _ name: String, _ target: AXUIElement) -> Bool {
    guard let focused = attr(e, name) else { return false }
    return CFEqual(focused, target)
}

private func postHIDKey(_ code: CGKeyCode, flags: CGEventFlags = []) throws {
    let source = CGEventSource(stateID: .hidSystemState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
        throw Failure("event_creation_failed")
    }
    down.flags = flags
    up.flags = flags
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
}

final class MacLauncher: Launcher {
    let process: NSRunningApplication
    private let app: AXUIElement

    init() throws {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive")
        guard apps.count == 1 else { throw Failure(apps.isEmpty ? "not_running" : "multiple_instances") }
        guard AXIsProcessTrusted() else { throw Failure("accessibility_not_trusted") }
        process = apps[0]
        app = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.8)
    }

    func read() throws -> Screen {
        guard !process.isTerminated, let windows = attr(app, "AXWindows") as? [AXUIElement] else {
            throw Failure("windows_unavailable")
        }
        let launchers = windows.filter { attr($0, "AXTitle") as? String == "Skydive Launcher" }
        guard launchers.count == 1 else { throw Failure("launcher_missing_or_ambiguous") }
        let window = launchers[0]
        var state = Screen(window: window, frame: axRect(window))
        var count = 0

        func visit(_ node: AXUIElement, _ path: [String], _ firstGroup: Bool) throws {
            count += 1
            guard count <= 160, path.count < 10, let role = attr(node, "AXRole") as? String else {
                throw Failure("unexpected_ui_tree")
            }
            switch role {
            case "AXTextArea":
                guard state.editor == nil else { throw Failure("unexpected_or_multiple_editors") }
                state.editor = node
            case "AXButton":
                let name = attr(node, "AXDescription") as? String
                if name == "Dismiss Slow connection" { state.slowConnection = true }
                if firstGroup && path == ["AXWindow", "AXGroup", "AXGroup"],
                   name == "Expand voice input", attr(node, "AXEnabled") as? Bool == true {
                    guard state.expandButton == nil else { throw Failure("multiple_expand_buttons") }
                    state.expandButton = node
                }
                if let v = attr(node, "AXValue") as? String,
                   ["Listening", "Thinking", "Working", "Responding", "Speaking", "Processing", "Idle"].contains(v) {
                    state.voice = v
                }
            case "AXStaticText", "AXUnknown", "AXScrollBar":
                break
            default:
                guard let children = attr(node, "AXChildren") as? [AXUIElement] else {
                    throw Failure("children_unavailable")
                }
                for (i, child) in children.enumerated() {
                    try visit(child, path + [role], firstGroup && (path.count != 1 || i == 0))
                }
            }
        }
        try visit(window, [], true)

        if let e = state.editor {
            state.text = attr(e, "AXValue") as? String
            var settable: DarwinBoolean = false
            state.writable = AXUIElementIsAttributeSettable(e, "AXSelectedText" as CFString, &settable) == .success && settable.boolValue
            state.focused = attr(e, "AXFocused") as? Bool == true
                && matches(app, "AXFocusedWindow", window)
                && matches(app, "AXFocusedUIElement", e)
        }
        state.front = attr(app, "AXFrontmost") as? Bool == true && process.isActive
        return state
    }

    func activate() throws {
        guard !process.isTerminated, process.activate(options: []) else {
            throw Failure("activation_failed")
        }
    }

    func expand(_ button: AXUIElement) throws {
        guard AXUIElementPerformAction(button, "AXPress" as CFString) == .success else {
            throw Failure("expand_failed")
        }
    }

    func focus(_ editor: AXUIElement) throws {
        guard AXUIElementSetAttributeValue(editor, "AXFocused" as CFString, kCFBooleanTrue) == .success else {
            throw Failure("focus_failed")
        }
    }

    // Paste via temporary pasteboard swap + HID Cmd+V so SwiftUI's text binding updates,
    // then immediately restore the user's previous pasteboard contents.
    func insert(_ text: String, into editor: AXUIElement) throws {
        guard attr(editor, "AXValue") as? String == "",
              matches(app, "AXFocusedUIElement", editor),
              attr(editor, "AXFocused") as? Bool == true,
              attr(app, "AXFrontmost") as? Bool == true,
              process.isActive else {
            throw Failure("unsafe_selection_or_focus")
        }

        let pb = NSPasteboard.general
        var saved: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pb.pasteboardItems ?? [] {
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { dict[type] = data }
            }
            if !dict.isEmpty { saved.append(dict) }
        }
        defer {
            pb.clearContents()
            if !saved.isEmpty {
                let restored: [NSPasteboardItem] = saved.map { dict in
                    let item = NSPasteboardItem()
                    for (type, data) in dict { item.setData(data, forType: type) }
                    return item
                }
                pb.writeObjects(restored)
            }
        }

        pb.clearContents()
        guard pb.setString(text, forType: .string) else {
            throw Failure("pasteboard_write_failed")
        }
        try postHIDKey(9, flags: .maskCommand) // Cmd+V

        for _ in 0..<10 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
            if let current = attr(editor, "AXValue") as? String, current.utf8.elementsEqual(text.utf8) {
                return
            }
        }
        throw Failure("insert_failed_check_editor")
    }

    func enter(_ editor: AXUIElement, expected: String) throws {
        guard let text = attr(editor, "AXValue") as? String,
              text.utf8.elementsEqual(expected.utf8),
              matches(app, "AXFocusedUIElement", editor),
              attr(editor, "AXFocused") as? Bool == true,
              attr(app, "AXFrontmost") as? Bool == true,
              !process.isTerminated, process.isActive else {
            throw Failure("cannot_post_return")
        }
        try postHIDKey(36) // Return
    }

    func clearExact(_ expected: String, from editor: AXUIElement) {
        guard let current = attr(editor, "AXValue") as? String,
              current.utf8.elementsEqual(expected.utf8) else { return }
        _ = AXUIElementSetAttributeValue(editor, "AXValue" as CFString, "" as CFString)
    }

    func pause() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08)) }
}
