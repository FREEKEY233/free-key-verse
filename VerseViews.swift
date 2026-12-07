import AppKit

final class VerseTimeline: NSView {
    let duration: Double
    var preview: (Double) -> String
    var commit: (Double) -> Void
    private var dragging = false
    private var committed = false
    private var activeTouch: NSTouch?
    private var position: Double
    private let inset: CGFloat = 10

    init(frame: NSRect, duration: Double, position: Double, preview: @escaping (Double) -> String,
         commit: @escaping (Double) -> Void) {
        self.duration = duration
        self.position = position
        self.preview = preview
        self.commit = commit
        super.init(frame: frame)
        allowedTouchTypes = .direct
        setAccessibilityLabel("播放进度")
    }

    required init?(coder: NSCoder) { nil }

    func follow(_ position: Double) {
        guard !dragging, !committed else { return }
        self.position = position
        needsDisplay = true
    }

    private func scrub(at x: CGFloat) {
        let fraction = (x - inset) / max(1, bounds.width - inset * 2)
        position = duration * min(1, max(0, fraction))
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard !committed, activeTouch == nil else { return }
        dragging = true
        scrub(at: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseDragged(with event: NSEvent) {
        if dragging, activeTouch == nil { scrub(at: convert(event.locationInWindow, from: nil).x) }
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging, activeTouch == nil else { return }
        finish(at: convert(event.locationInWindow, from: nil).x)
    }

    override func touchesBegan(with event: NSEvent) {
        guard !committed, !dragging,
              let touch = event.touches(matching: .began, in: self).first(where: { $0.type == .direct }),
              bounds.contains(touch.location(in: self)) else { return }
        activeTouch = touch
        dragging = true
        scrub(at: touch.location(in: self).x)
    }

    private func trackedTouch(_ phase: NSTouch.Phase, in event: NSEvent) -> NSTouch? {
        guard let activeTouch else { return nil }
        return event.touches(matching: phase, in: self).first { $0.identity.isEqual(activeTouch.identity) }
    }

    override func touchesMoved(with event: NSEvent) {
        if let touch = trackedTouch(.moved, in: event) { scrub(at: touch.location(in: self).x) }
    }

    override func touchesEnded(with event: NSEvent) {
        guard let touch = trackedTouch(.ended, in: event) else { return }
        activeTouch = nil
        finish(at: touch.location(in: self).x)
    }

    override func touchesCancelled(with event: NSEvent) {
        guard activeTouch != nil else { return }
        activeTouch = nil
        dragging = false
    }

    private func finish(at x: CGFloat) {
        scrub(at: x)
        dragging = false
        committed = true
        commit(position)
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: inset, y: 4, width: bounds.width - 2 * inset, height: 4)
        let fraction = min(1, max(0, position / duration))
        let progressX = track.minX + track.width * fraction
        NSColor(white: 0.26, alpha: 1).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        NSColor(white: 0.90, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: progressX - track.minX,
                                       height: track.height), xRadius: 2, yRadius: 2).fill()
        NSBezierPath(ovalIn: NSRect(x: progressX - 4, y: 2, width: 8, height: 8)).fill()

        let text = "\(Self.timeLabel(position)) / \(Self.timeLabel(duration))    \(preview(position))"
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ])
        label.draw(in: NSRect(x: inset, y: 12, width: track.width, height: 17))
    }

    private static func timeLabel(_ time: Double) -> String {
        let seconds = Int(max(0, time))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

final class ControlIndicator {
    enum Target {
        case screen, keyboard, volume(muted: Bool)

        var title: String {
            switch self {
            case .screen: String(localized: "显示器", defaultValue: "显示器")
            case .keyboard: String(localized: "键盘背光", defaultValue: "键盘背光")
            case .volume(let muted): muted ? "系统音量 · 已静音" : "系统音量"
            }
        }

        var symbols: (low: String, high: String) {
            switch self {
            case .screen: ("sun.min.fill", "sun.max.fill")
            case .keyboard: ("light.min", "light.max")
            case .volume(let muted): ("speaker.fill", muted ? "speaker.slash.fill" : "speaker.wave.3.fill")
            }
        }
    }

    private let size = NSSize(width: 292, height: 64)
    private let title = NSTextField(labelWithString: "")
    private let lowIcon = NSImageView(frame: NSRect(x: 13, y: 14, width: 16, height: 16))
    private let highIcon = NSImageView(frame: NSRect(x: 263, y: 14, width: 16, height: 16))
    private let scale = ControlScale(frame: NSRect(x: 34, y: 10, width: 224, height: 15))
    private let panel: NSPanel
    private var hideTimer: Timer?

    init() {
        let bounds = NSRect(origin: .zero, size: size)
        panel = NSPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let content = NSView(frame: bounds)
        title.frame = NSRect(x: 15, y: 39, width: 262, height: 16)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        content.addSubview(title)
        for icon in [lowIcon, highIcon] {
            icon.contentTintColor = .labelColor
            icon.imageScaling = .scaleProportionallyDown
            content.addSubview(icon)
        }
        content.addSubview(scale)

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.style = .regular
            glass.cornerRadius = 22
            glass.contentView = content
            panel.contentView = glass
        } else {
            let background = NSVisualEffectView(frame: bounds)
            background.material = .hudWindow
            background.blendingMode = .behindWindow
            background.state = .active
            background.wantsLayer = true
            background.layer?.cornerRadius = 22
            background.layer?.masksToBounds = true
            background.addSubview(content)
            panel.contentView = background
        }
    }

    func show(_ target: Target, level: CGFloat, status: String? = nil) {
        guard let screen = NSScreen.main else { return }
        panel.title = target.title
        title.stringValue = status.map { "\(target.title) · \($0)" } ?? target.title
        let symbols = target.symbols
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        lowIcon.image = NSImage(systemSymbolName: symbols.low, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        highIcon.image = NSImage(systemSymbolName: symbols.high, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        scale.level = min(1, max(0, level))
        panel.setAccessibilityValue("\(Int((scale.level * 100).rounded()))%")

        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.maxX - size.width - 12, y: visible.maxY - size.height - 8)
        let entering = !panel.isVisible
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if entering {
            panel.alphaValue = reduceMotion ? 1 : 0
            panel.setFrameOrigin(NSPoint(x: origin.x, y: origin.y + (reduceMotion ? 0 : 5)))
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0 : 0.16
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(origin)
        }
        hideTimer?.invalidate()
        let timer = Timer(timeInterval: status == nil ? 1.2 : 2.5, repeats: false) { [weak self] _ in
            self?.hide()
        }
        hideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func hide() {
        hideTimer = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.hideTimer == nil else { return }
            self.panel.orderOut(nil)
        }
    }
}

private final class ControlScale: NSView {
    var level: CGFloat = 0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 0, y: bounds.height - 6, width: bounds.width, height: 6)
        let color = NSColor.labelColor
        color.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        if level > 0 {
            color.setFill()
            let filled = NSRect(x: 0, y: track.minY, width: track.width * level, height: track.height)
            NSBezierPath(roundedRect: filled, xRadius: 3, yRadius: 3).fill()
        }

        let steps = 16
        for index in 0...steps {
            let position = CGFloat(index) / CGFloat(steps)
            color.withAlphaComponent(position <= level ? 0.85 : 0.22).setFill()
            let x = (bounds.width - 2) * position
            NSBezierPath(ovalIn: NSRect(x: x, y: 2, width: 2, height: 2)).fill()
        }
    }
}
