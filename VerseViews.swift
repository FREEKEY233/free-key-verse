import AppKit

final class VerseTimeline: NSView {
    let duration: Double
    var preview: (Double) -> String
    var commit: (Double) -> Void
    private var dragging = false
    private var committed = false
    private var position: Double
    private let inset: CGFloat = 10

    init(frame: NSRect, duration: Double, position: Double, preview: @escaping (Double) -> String,
         commit: @escaping (Double) -> Void) {
        self.duration = duration
        self.position = position
        self.preview = preview
        self.commit = commit
        super.init(frame: frame)
        setAccessibilityLabel("播放进度")
    }

    required init?(coder: NSCoder) { nil }

    func follow(_ position: Double) {
        guard !dragging, !committed else { return }
        self.position = position
        needsDisplay = true
    }

    private func scrub(_ event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        let fraction = (location.x - inset) / max(1, bounds.width - inset * 2)
        position = duration * min(1, max(0, fraction))
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard !committed else { return }
        dragging = true
        scrub(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if dragging { scrub(event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        scrub(event)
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

final class VerseHeartPreview: NSView {
    private let pink = NSColor(srgbRed: 1, green: 0.37, blue: 0.66, alpha: 1)
    private var startedAt = 0.0
    private var timer: Timer?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func play() {
        timer?.invalidate()
        startedAt = ProcessInfo.processInfo.systemUptime
        isHidden = false
        let animation = Timer(timeInterval: 1 / 45, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if ProcessInfo.processInfo.systemUptime - self.startedAt >= 1.45 {
                self.isHidden = true
                timer.invalidate()
            }
            self.needsDisplay = true
        }
        timer = animation
        RunLoop.main.add(animation, forMode: .common)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.94).setFill()
        bounds.fill()
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        for index in 0..<3 {
            let wave = (elapsed - Double(index) * 0.15) / 1.1
            guard (0..<1).contains(wave) else { continue }
            let expansion = 1 - pow(1 - wave, 2)
            let path = heart(width: 18 + 36 * expansion)
            pink.withAlphaComponent(0.72 * pow(1 - wave, 1.5)).setStroke()
            path.lineWidth = 1.35
            path.stroke()
        }
        pink.withAlphaComponent(min(1, max(0, (1.45 - elapsed) * 5))).setFill()
        heart(width: 16 + 2 * sin(min(1, elapsed / 0.3) * .pi)).fill()
    }

    private func heart(width: CGFloat) -> NSBezierPath {
        let height = width * 0.84
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: bounds.midX + x * width, y: bounds.midY + y * height)
        }
        let path = NSBezierPath()
        path.move(to: point(0, -0.46))
        path.curve(to: point(-0.46, 0.14), controlPoint1: point(-0.18, -0.28), controlPoint2: point(-0.49, -0.08))
        path.curve(to: point(0, 0.29), controlPoint1: point(-0.46, 0.48), controlPoint2: point(-0.17, 0.62))
        path.curve(to: point(0.46, 0.14), controlPoint1: point(0.17, 0.62), controlPoint2: point(0.46, 0.48))
        path.curve(to: point(0, -0.46), controlPoint1: point(0.49, -0.08), controlPoint2: point(0.18, -0.28))
        path.close()
        return path
    }
}
