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
