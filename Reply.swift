import Cocoa

final class ReplyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    let input = NSTextView(frame: .zero)
    private(set) var reply: String?
    private(set) var cancelled = false

    var isComposing: Bool {
        if input.hasMarkedText() { return true }
        return !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(title: String, nearAXFrame: CGRect? = nil) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 186),
            styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        self.title = title
        titlebarAppearsTransparent = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = .floating

        if let visible = ReplyPanel.pickScreen(forAXFrame: nearAXFrame)?.visibleFrame {
            setFrameOrigin(NSPoint(x: visible.maxX - frame.width - 20, y: visible.minY + 20))
        }

        let visual = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 400, height: 186))
        visual.material = .hudWindow
        visual.state = .active
        visual.blendingMode = .behindWindow
        contentView = visual

        let label = NSTextField(labelWithString: "Write your final response and click Send (⌘↩):")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.frame = NSRect(x: 14, y: 138, width: 372, height: 18)
        visual.addSubview(label)

        let scroll = NSScrollView(frame: NSRect(x: 14, y: 46, width: 372, height: 86))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6

        input.frame = NSRect(origin: .zero, size: scroll.contentSize)
        input.isRichText = false
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.font = .systemFont(ofSize: 13.5)
        input.textContainerInset = NSSize(width: 4, height: 4)
        input.setAccessibilityLabel("Final reply")
        scroll.documentView = input
        visual.addSubview(scroll)

        let send = NSButton(title: "Send", target: self, action: #selector(deliver))
        send.frame = NSRect(x: 302, y: 10, width: 84, height: 28)
        send.bezelStyle = .rounded
        send.bezelColor = .controlAccentColor
        // Use Cmd+Return so plain Return stays available for newlines and IME candidate confirmation.
        send.keyEquivalent = "\r"
        send.keyEquivalentModifierMask = .command
        visual.addSubview(send)

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(abortWait))
        cancel.frame = NSRect(x: 14, y: 10, width: 84, height: 28)
        cancel.bezelStyle = .rounded
        visual.addSubview(cancel)
    }

    static func pickScreen(forAXFrame axFrame: CGRect?) -> NSScreen? {
        if let axFrame, let primary = NSScreen.screens.first {
            let center = NSPoint(x: axFrame.midX, y: primary.frame.maxY - axFrame.midY)
            if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return match
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    @objc private func deliver() {
        guard !cancelled, reply == nil, !input.hasMarkedText() else { return }
        guard !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        reply = input.string
    }

    @objc private func abortWait() {
        cancelled = true
    }
}

final class ReplyPanelChannel: ReplyChannel {
    let title: String
    let correlationToken: String
    private let panel: ReplyPanel
    private var isOpen = false

    var promptInstructions: String {
        "When finished, write your final reply into the window titled \"\(title)\" in the bottom-right corner and click \"Send\"."
    }

    init(nearAXFrame: CGRect?) {
        let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
        let windowTitle = "Skydive Reply · \(token)"
        self.title = windowTitle
        self.correlationToken = windowTitle

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        self.panel = ReplyPanel(title: windowTitle, nearAXFrame: nearAXFrame)
    }

    func open() throws {
        guard !isOpen else { return }
        isOpen = true
        panel.orderFrontRegardless()
    }

    func poll(timeout: TimeInterval) throws -> ReplyEvent {
        let clamped = max(0, timeout)
        if let event = NSApp.nextEvent(
            matching: .any,
            until: Date(timeIntervalSinceNow: clamped),
            inMode: .default,
            dequeue: true
        ) {
            NSApp.sendEvent(event)
        }
        NSApp.updateWindows()

        if let reply = panel.reply { return .replied(reply) }
        if panel.cancelled { return .cancelled }
        return panel.isComposing ? .composing : .pending
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        panel.orderOut(nil)
    }
}
