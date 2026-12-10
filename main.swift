import AppKit
import ApplicationServices
import Carbon
import Darwin
import QuartzCore
import CoreText
import ServiceManagement
import CryptoKit
import UniformTypeIdentifiers

struct Playback: Decodable {
    let resourceId: String?
    let trackId: String?
    let current: Double

    var id: String? {
        let value = resourceId.flatMap { $0.isEmpty ? nil : $0 } ?? trackId
        guard let value, !value.isEmpty, value.utf8.count <= 20,
              value.utf8.allSatisfy({ (48...57).contains($0) }),
              current.isFinite, current >= 0, current < 86_400 else { return nil }
        return value
    }
}

struct PlayerModeRecord: Decodable {
    let playingMode: String
}

final class NetEaseState<Value: Decodable> {
    private static var root: URL { FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.netease.163music/Documents/storage/CEFCache/Local Storage/leveldb")
    }
    private let marker: Data
    private let maxEncodedLength: Int
    private let encodedRun = try! NSRegularExpression(pattern: "[a-zA-Z0-9+/=]{24,}")
    private let accepts: (Value) -> Bool
    private var filesRead: [URL: Date] = [:]
    private var newestPlaybackWrite = Date.distantPast

    init(marker: String, maxEncodedLength: Int, accepts: @escaping (Value) -> Bool = { _ in true }) {
        self.marker = Data(marker.utf8)
        self.maxEncodedLength = maxEncodedLength
        self.accepts = accepts
    }

    func read(force: Bool = false) -> (Value, Data)? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        let candidates = files.compactMap { url -> (URL, Date, Int)? in
            guard ["log", "ldb"].contains(url.pathExtension),
                  let attributes = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let date = attributes.contentModificationDate, let size = attributes.fileSize else { return nil }
            return (url, date, size)
        }.sorted { $0.1 > $1.1 }

        for (file, date, size) in candidates where (force || filesRead[file] != date) && date >= newestPlaybackWrite {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            let start = max(0, (size / 32_768 - 8) * 32_768)
            guard (try? handle.seek(toOffset: UInt64(start))) != nil,
                  let data = try? handle.read(upToCount: 294_912) else { continue }
            filesRead[file] = date
            if file.pathExtension == "log", let decoded = decodeLog(data) {
                newestPlaybackWrite = date
                return decoded
            }
            var end = data.endIndex
            while end > data.startIndex,
                  let match = data.range(of: marker, options: .backwards, in: data.startIndex..<end) {
                let tail = data[match.upperBound..<min(data.endIndex, match.upperBound + maxEncodedLength + 16)]
                if let decoded = decode(tail) {
                    newestPlaybackWrite = date
                    return decoded
                }
                end = match.lowerBound
            }
        }
        return nil
    }

    private func decodeLog(_ data: Data) -> (Value, Data)? {
        let blockSize = 32_768
        var fragments: Data?
        var latest: (Value, Data)?
        for block in stride(from: 0, to: data.count, by: blockSize) {
            let limit = min(block + blockSize, data.count)
            var position = block
            while position + 7 <= limit {
                let length = Int(data[position + 4]) | (Int(data[position + 5]) << 8)
                let type = data[position + 6]
                let start = position + 7
                guard length > 0, length <= limit - start else { break }
                let part = data[start..<(start + length)]
                position = start + length
                switch type {
                case 1:
                    if let item = decodeBatch(Data(part)) { latest = item }
                    fragments = nil
                case 2:
                    fragments = Data(part)
                case 3:
                    fragments?.append(part)
                case 4:
                    if var complete = fragments {
                        complete.append(part)
                        if let item = decodeBatch(complete) { latest = item }
                    }
                    fragments = nil
                default:
                    fragments = nil
                }
            }
        }
        return latest
    }

    private func decodeBatch(_ batch: Data) -> (Value, Data)? {
        var position = 12
        var result: (Value, Data)?
        func field() -> Data? {
            var length = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                guard position < batch.count else { return nil }
                let next = batch[position]
                position += 1
                length |= Int(next & 127) << shift
                if next & 128 == 0 {
                    guard length <= batch.count - position else { return nil }
                    let range = position..<(position + length)
                    position += length
                    return batch[range]
                }
            }
            return nil
        }
        while position < batch.count {
            let type = batch[position]
            position += 1
            guard let key = field() else { break }
            if type == 0 { continue }
            guard type == 1, let value = field() else { break }
            if key.suffix(marker.count) == marker, let decoded = decode(value) { result = decoded }
        }
        return result
    }

    private func decode(_ tail: Data.SubSequence) -> (Value, Data)? {
        let text = String(decoding: tail, as: UTF8.self)
        let range = NSRange(text.startIndex..., in: text)
        for match in encodedRun.matches(in: text, range: range) {
            guard let range = Range(match.range, in: text) else { continue }
            let run = text[range].utf8
            guard run.count <= maxEncodedLength + 12 else { continue }
            for prefix in 0...min(12, run.count - 24) {
                for suffix in 0...min(12, run.count - prefix - 24) {
                    guard (run.count - prefix - suffix).isMultiple(of: 4),
                          let encrypted = Data(base64Encoded: String(decoding: run.dropFirst(prefix).dropLast(suffix), as: UTF8.self)),
                          let json = LyricsDecodeState(encrypted),
                          let state = try? JSONDecoder().decode(Value.self, from: json),
                          accepts(state) else { continue }
                    return (state, encrypted)
                }
            }
        }
        return nil
    }
}

struct WordTiming: Equatable {
    let start: Double
    let end: Double
    let textEnd: Int
}

struct Lyric {
    let time: Double
    let text: String
    var sungEnd: Double?
    var words: [WordTiming] = []

    func end(before nextLine: Double?) -> Double {
        if let sungEnd {
            return min(sungEnd, nextLine ?? sungEnd)
        }
        if let nextLine, nextLine - time < 9 { return nextLine }
        return time + 4
    }

    func lineHighlight(at position: Double, until nextLine: Double?) -> Double {
        let duration = max(0.001, end(before: nextLine) - time)
        return min(1, max(0, (position - time) / duration))
    }
}

func parseYRC(_ source: String) -> [Lyric] {
    let header = try! NSRegularExpression(pattern: #"^\[(\d+),(\d+)\]"#)
    let tag = try! NSRegularExpression(pattern: #"\((\d+),(\d+),\d+\)"#)
    return source.components(separatedBy: .newlines).compactMap { row -> Lyric? in
        let line = row as NSString
        let range = NSRange(location: 0, length: line.length)
        guard let prefix = header.firstMatch(in: row, range: range),
              let time = Double(line.substring(with: prefix.range(at: 1))) else { return nil }
        let start = NSMaxRange(prefix.range)
        let tags = tag.matches(in: row, range: NSRange(location: start, length: line.length - start))
        var text = ""
        var sungEnd = time
        var words: [WordTiming] = []
        for (index, field) in tags.enumerated() {
            let start = NSMaxRange(field.range)
            let end = index + 1 < tags.count ? tags[index + 1].range.location : line.length
            guard end > start, let onset = Double(line.substring(with: field.range(at: 1))),
                  let duration = Double(line.substring(with: field.range(at: 2))) else { continue }
            text += line.substring(with: NSRange(location: start, length: end - start))
            let wordEnd = onset + max(1, duration)
            sungEnd = max(sungEnd, wordEnd)
            words.append(WordTiming(start: onset / 1000, end: wordEnd / 1000, textEnd: text.utf16.count))
        }
        return text.isEmpty ? nil : Lyric(time: time / 1000, text: text, sungEnd: sungEnd / 1000, words: words)
    }.sorted { $0.time < $1.time }
}

func parseLRC(_ source: String) -> [Lyric] {
    let tag = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{2}(?:\.\d{1,3})?)\]"#)
    let offsetPattern = try! NSRegularExpression(pattern: #"(?i)\[offset:\s*([+-]?\d+)\s*\]"#)
    let sourceRange = NSRange(source.startIndex..., in: source)
    var offset = 0.0
    if let result = offsetPattern.firstMatch(in: source, range: sourceRange),
       let value = Range(result.range(at: 1), in: source) {
        offset = (Double(source[value]) ?? 0) / 1000
    }
    return source.components(separatedBy: .newlines).flatMap { line -> [Lyric] in
        let matches = tag.matches(in: line, range: NSRange(line.startIndex..., in: line))
        guard let last = matches.last, let range = Range(last.range, in: line) else { return [] }
        let text = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        return matches.compactMap { item in
            guard let minRange = Range(item.range(at: 1), in: line),
                  let secRange = Range(item.range(at: 2), in: line),
                  let minutes = Double(line[minRange]), let seconds = Double(line[secRange]) else { return nil }
            return Lyric(time: max(0, minutes * 60 + seconds - offset), text: text)
        }
    }.sorted { $0.time < $1.time }
}

private func lyricPosition(_ position: Double, offsetTenths: Int) -> Double {
    position + Double(offsetTenths) / 10
}

private struct WordHighlight {
    private struct Span {
        let time: ClosedRange<Double>
        let width: ClosedRange<CGFloat>
    }
    private let spans: [Span]

    init?(words: [WordTiming], lineStart: Double, widthAtTextEnd: (Int) -> CGFloat) {
        guard !words.isEmpty else { return nil }
        var groups: [WordTiming] = []
        for word in words {
            if let previous = groups.last {
                guard word.start >= previous.start else { return nil }
                if word.start == previous.start {
                    groups[groups.count - 1] = WordTiming(start: previous.start, end: max(previous.end, word.end),
                                                          textEnd: word.textEnd)
                    continue
                }
            }
            groups.append(word)
        }
        var spans: [Span] = []
        var width: CGFloat = 0
        for (index, word) in groups.enumerated() {
            let nextStart = index + 1 < groups.count ? groups[index + 1].start : .infinity
            let start = max(lineStart, word.start)
            let end = min(word.end, nextStart)
            guard end > start else { return nil }
            let nextWidth = widthAtTextEnd(word.textEnd)
            guard nextWidth >= width else { return nil }
            spans.append(Span(time: start...end, width: width...nextWidth))
            width = nextWidth
        }
        self.spans = spans
    }

    func width(at position: Double) -> CGFloat {
        guard let span = spans.first(where: { position < $0.time.upperBound }) else {
            return spans.last?.width.upperBound ?? 0
        }
        let duration = span.time.upperBound - span.time.lowerBound
        let fraction = CGFloat(max(0, position - span.time.lowerBound) / duration)
        return span.width.lowerBound + (span.width.upperBound - span.width.lowerBound) * fraction
    }
}

private struct PlaybackClock {
    private let correctionWindow = 4.0
    private let maximumRateCorrection = 0.10
    private let seekThreshold = 1.5
    private var anchor = 0.0
    private var anchorTime = 0.0
    private var rateCorrection = 0.0
    private var latestSampleTime = -Double.infinity
    private var possibleSeek: (position: Double, time: Double, running: Bool)?
    private var lastCacheSample: (position: Double, time: Double, running: Bool)?
    private var lastCacheJump = -Double.infinity
    private(set) var isRunning = false

    func position(at now: Double) -> Double {
        guard isRunning else { return anchor }
        let elapsed = max(0, now - anchorTime)
        return anchor + elapsed + min(elapsed, correctionWindow) * rateCorrection
    }

    mutating func reset(to position: Double, at now: Double, running: Bool) {
        anchor = position
        anchorTime = now
        isRunning = running
        rateCorrection = 0
        latestSampleTime = -.infinity
        possibleSeek = nil
        lastCacheSample = nil
        lastCacheJump = -.infinity
    }

    mutating func setRunning(_ running: Bool, at now: Double) {
        guard isRunning != running else { return }
        anchor = position(at: now)
        anchorTime = now
        isRunning = running
        rateCorrection = 0
        possibleSeek = nil
    }

    mutating func synchronize(_ position: Double, sampledAt: Double, running: Bool, at now: Double,
                             immediately: Bool = false, fromCache: Bool = false) {
        guard immediately || sampledAt > latestSampleTime else { return }
        let reported = position + (running ? max(0, now - sampledAt) : 0)
        let current = self.position(at: now)
        let error = reported - current
        let pausedSeek = !running && !isRunning && abs(error) >= 1
        var cacheJump = false
        if fromCache, let previous = lastCacheSample, now - lastCacheJump >= 1.2 {
            // NetEase records whole seconds, so only trust a first sample when its
            // displacement is clearly outside the range of ordinary playback.
            let elapsed = previous.running || running ? sampledAt - previous.time : 0
            let change = position - previous.position
            cacheJump = pausedSeek || (abs(error) >= 3 && (change <= -3 || change >= elapsed + 2.5))
        }
        if immediately || cacheJump {
            reset(to: reported, at: now, running: running)
            if cacheJump { lastCacheJump = now }
        } else if abs(error) >= seekThreshold || pausedSeek {
            // Confirm ambiguous jumps. After a fast cache jump, a trailing write
            // needs a second independent sample before it can move the playhead back.
            setRunning(running, at: now)
            let tolerance = fromCache && running ? 1.15 : 0.4
            if let seek = possibleSeek, seek.running == running,
               abs(reported - (seek.position + (running ? now - seek.time : 0))) < tolerance {
                reset(to: reported, at: now, running: running)
            } else {
                possibleSeek = (reported, now, running)
            }
        } else {
            setRunning(running, at: now)
            possibleSeek = nil
            if running {
                anchor = current
                anchorTime = now
                rateCorrection = abs(error) < 0.06 ? 0
                    : min(maximumRateCorrection, max(-maximumRateCorrection, error / correctionWindow))
            }
        }
        latestSampleTime = sampledAt
        if fromCache { lastCacheSample = (position, sampledAt, running) }
    }
}

private struct EntryCue {
    let lineTime: Double
    private static let length = 5.0
    private static let fade = 0.24
    private static let rest = 0.18

    init?(at position: Double, after line: Lyric?, next: Double?) {
        guard let next, next - position > 0, next - position <= Self.length else { return nil }
        if let line, !line.text.isEmpty {
            let end = line.end(before: next)
            guard next - end >= Self.length else { return nil }
        }
        lineTime = next
    }

    func dots(at position: Double) -> Int {
        min(5, max(1, 6 - Int(ceil(lineTime - position))))
    }

    func opacity(at position: Double) -> CGFloat {
        CGFloat(min(1, max(0, (lineTime - position - Self.rest) / Self.fade)))
    }
}

private func karaokeShift(litWidth: CGFloat, visibleWidth: CGFloat, overflow: CGFloat) -> CGFloat {
    let lookahead = min(52, visibleWidth * 0.15)
    return min(overflow, max(0, litWidth - (visibleWidth - lookahead)))
}

private func resolvedSymbol(_ symbol: String, color: NSColor, pointSize: CGFloat,
                            weight: NSFont.Weight = .semibold) -> NSImage? {
    guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) else { return nil }
    return NSImage(size: image.size, flipped: false) { rect in
        image.draw(in: rect)
        color.setFill()
        rect.fill(using: .sourceIn)
        return true
    }
}

private func speakerWaves(for volume: Float) -> Int {
    switch volume {
    case ...0: 0
    case ...0.33: 1
    case ...0.66: 2
    default: 3
    }
}

private func volumeGlyph(waves: Int, muted: Bool) -> NSImage? {
    let name = waves == 0 ? "speaker.fill" : "speaker.wave.\(waves).fill"
    let waveColor: NSColor = muted ? NSColor(white: 0.56, alpha: 1) : .white
    let configuration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        .applying(.init(paletteColors: [.white, waveColor]))
    guard let speaker = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration) else { return nil }
    return NSImage(size: NSSize(width: 31, height: 22), flipped: false) { rect in
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)

        let glyphFrame = NSRect(x: rect.minX + 1, y: rect.midY - speaker.size.height / 2,
                                width: speaker.size.width, height: speaker.size.height)
        speaker.draw(in: glyphFrame)
        if muted {
            let slash = CGMutablePath()
            slash.move(to: CGPoint(x: rect.minX + 5, y: rect.midY + 7))
            slash.addLine(to: CGPoint(x: rect.minX + 19, y: rect.midY - 7))
            context.setLineCap(.round)
            context.setBlendMode(.clear)
            context.setLineWidth(3.3)
            context.addPath(slash)
            context.strokePath()
            context.setBlendMode(.normal)
            context.setStrokeColor(NSColor(white: 0.85, alpha: 1).cgColor)
            context.setLineWidth(1.4)
            context.addPath(slash)
            context.strokePath()
        }

        context.endTransparencyLayer()
        context.restoreGState()
        return true
    }
}

private func volumeStepGlyph(increase: Bool, level: Int) -> NSImage? {
    guard let speaker = resolvedSymbol("speaker.fill", color: .white, pointSize: 17, weight: .medium) else { return nil }
    let strength = increase ? level : 8 - level
    let halfLength = 2.5 + CGFloat(strength) * 0.75
    return NSImage(size: NSSize(width: 40, height: 22), flipped: false) { rect in
        speaker.draw(in: NSRect(x: rect.minX + 2, y: rect.midY - speaker.size.height / 2,
                                width: speaker.size.width, height: speaker.size.height))
        // Keep both ends inside the image at the largest size, with a fixed center.
        let center = NSPoint(x: rect.minX + 29, y: rect.midY)
        let mark = NSBezierPath()
        mark.lineWidth = 2
        mark.lineCapStyle = .round
        mark.move(to: NSPoint(x: center.x - halfLength, y: center.y))
        mark.line(to: NSPoint(x: center.x + halfLength, y: center.y))
        if increase {
            mark.move(to: NSPoint(x: center.x, y: center.y - halfLength))
            mark.line(to: NSPoint(x: center.x, y: center.y + halfLength))
        }
        NSColor.white.setStroke()
        mark.stroke()
        return true
    }
}

private final class ControlTransitionView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct PlaybackButtonState {
    private(set) var showsPause: Bool?
    private var trackChangeUntil = -Double.infinity
    private var firstChangedSample: Double?
    private var directPressUntil = -Double.infinity

    mutating func beginTrackChange(at now: Double, awaitingTrack: Bool = false) {
        trackChangeUntil = now + (awaitingTrack ? 1.2 : 0.85)
        firstChangedSample = nil
        directPressUntil = -.infinity
    }

    mutating func pressPlayback(at now: Double) {
        trackChangeUntil = -.infinity
        firstChangedSample = nil
        directPressUntil = now + 0.9
    }

    // Returns true only for a settled playback action reported by the player.
    mutating func observe(running: Bool, at now: Double) -> Bool {
        guard now >= trackChangeUntil else { return false }
        if trackChangeUntil.isFinite {
            trackChangeUntil = -.infinity
            showsPause = running
            return false
        }
        guard let showsPause else {
            self.showsPause = running
            return false
        }
        guard showsPause != running else {
            firstChangedSample = nil
            return false
        }
        if now >= directPressUntil {
            let since = firstChangedSample ?? now
            firstChangedSample = since
            // The player's transport state can change before its new track is readable.
            let settleTime = running ? 0.30 : 0.65
            if now - since < settleTime { return false }
        }
        firstChangedSample = nil
        self.showsPause = running
        return now >= directPressUntil
    }
}

private final class PlaybackButton: NSButton {
    private let glyph = NSImageView()
    private var lastTouch = -Double.infinity
    private var showsPause: Bool?
    private(set) var showsMuted: Bool?
    private var shownWaves: Int?
    private var shownVolumeLevel: Int?
    private static let restingBackground = NSColor(white: 0.21, alpha: 1)

    convenience init(symbol: String, label: String, frame: NSRect, target: AnyObject, action: Selector) {
        self.init(title: "", target: target, action: action)
        self.frame = frame
        isBordered = false
        wantsLayer = true
        layer?.backgroundColor = Self.restingBackground.cgColor
        layer?.cornerRadius = 6
        setGlyph(symbol, label: label)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    func setGlyph(_ symbol: String, label: String, color: NSColor = .white) {
        // Match the apparent height of the native controls around these glyphs.
        let pointSize: CGFloat = switch symbol {
        case "play.fill": 19
        case "heart", "heart.fill": 16.5
        case "repeat", "repeat.1", "shuffle": 16.5
        default: 18
        }
        setGlyphImage(resolvedSymbol(symbol, color: color, pointSize: pointSize), label: label)
    }

    private func setGlyphImage(_ image: NSImage?, label: String) {
        setAccessibilityLabel(label)
        if glyph.superview == nil {
            glyph.frame = bounds
            glyph.imageScaling = .scaleNone
            glyph.wantsLayer = true
            glyph.setAccessibilityElement(false)
            addSubview(glyph)
        }
        glyph.image = image
    }

    func showPlaybackControl(pauses: Bool) {
        guard showsPause != pauses else { return }
        showsPause = pauses
        setGlyph(pauses ? "pause.fill" : "play.fill", label: pauses ? "暂停" : "播放")
    }

    func showMuteState(_ muted: Bool, volume: Float) {
        let waves = speakerWaves(for: volume)
        guard showsMuted != muted || shownWaves != waves else { return }
        showsMuted = muted
        shownWaves = waves
        let label = muted ? "已静音，点按取消静音" : "声音开启，点按静音"
        setGlyphImage(volumeGlyph(waves: waves, muted: muted), label: label)
    }

    func showVolumeStep(increase: Bool, volume: Float) {
        let level = Int((min(1, max(0, volume)) * 8).rounded())
        guard shownVolumeLevel != level else { return }
        shownVolumeLevel = level
        setGlyphImage(volumeStepGlyph(increase: increase, level: level),
                      label: increase ? "提高音量" : "降低音量")
    }

    func acknowledgePress() {
        lastTouch = ProcessInfo.processInfo.systemUptime
        flash()
    }

    func acknowledgeStateChange() {
        guard !isHiddenOrHasHiddenAncestor,
              ProcessInfo.processInfo.systemUptime - lastTouch >= 0.9 else { return }
        flash()
    }

    private func flash() {
        let flash = CABasicAnimation(keyPath: "backgroundColor")
        flash.fromValue = NSColor(white: 0.35, alpha: 1).cgColor
        flash.toValue = Self.restingBackground.cgColor
        flash.duration = 0.11
        flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(flash, forKey: "pressHighlight")
    }
}

private final class LyricLine: NSButton {
    private var bright = NSAttributedString()
    private var dim = NSAttributedString()
    private var textSize = NSSize.zero
    private var lyric: Lyric?
    private var wordHighlight: WordHighlight?
    private var nextLine: Double?
    private var karaoke = false
    private var clock = PlaybackClock()
    private var offsetTenths = 0
    private var changedAt = ProcessInfo.processInfo.systemUptime
    private var animation: Timer?
    private var drawingMoves = false
    private var cue: EntryCue?
    override var intrinsicContentSize: NSSize { NSSize(width: 464, height: 30) }

    func update(_ text: String, lyric: Lyric? = nil, nextLine: Double? = nil, karaoke: Bool = false,
                clock: PlaybackClock = PlaybackClock(), offsetTenths: Int = 0, moving: Bool, cue: EntryCue? = nil) {
        self.cue = cue
        let position = lyricPosition(clock.position(at: ProcessInfo.processInfo.systemUptime), offsetTenths: offsetTenths)
        let spoken = cue.map { "距下一句约 \(6 - $0.dots(at: position)) 秒" } ?? text
        setAccessibilityLabel(spoken.isEmpty ? "显示播放进度" : "\(spoken)，显示播放进度")
        let textChanged = bright.string != text
        if textChanged {
            bright = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 17, weight: .medium),
                .foregroundColor: NSColor(white: 0.98, alpha: 1),
            ])
            let inactive = NSMutableAttributedString(attributedString: bright)
            inactive.addAttribute(.foregroundColor, value: NSColor(white: 0.45, alpha: 1),
                                  range: NSRange(location: 0, length: inactive.length))
            dim = inactive
            textSize = bright.size()
            changedAt = ProcessInfo.processInfo.systemUptime
        }
        if textChanged || self.lyric?.time != lyric?.time || self.lyric?.words != lyric?.words ||
            self.karaoke != karaoke {
            wordHighlight = nil
            if karaoke, let lyric, !lyric.words.isEmpty {
                let layout = CTLineCreateWithAttributedString(bright)
                wordHighlight = WordHighlight(words: lyric.words, lineStart: lyric.time) { end in
                    end == bright.length ? textSize.width
                        : min(textSize.width, CTLineGetOffsetForStringIndex(layout, end, nil))
                }
            }
        }
        self.lyric = lyric
        self.nextLine = nextLine
        self.karaoke = karaoke
        self.clock = clock
        self.offsetTenths = offsetTenths
        drawingMoves = moving
        let animate = moving && (cue != nil || (karaoke && lyric != nil) || textSize.width > bounds.width - 16)
        if animate && animation == nil {
            animation = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
                self?.needsDisplay = true
            }
        } else if !animate {
            animation?.invalidate()
            animation = nil
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let now = ProcessInfo.processInfo.systemUptime
        let playhead = lyricPosition(clock.position(at: now), offsetTenths: offsetTenths)
        if let cue {
            let opacity = cue.opacity(at: playhead)
            guard opacity > 0 else { return }
            let dots = cue.dots(at: playhead)
            let diameter: CGFloat = 8
            for index in 0..<5 {
                let dot = NSRect(x: bounds.midX + CGFloat(index - 2) * 15 - diameter / 2,
                                 y: bounds.midY - diameter / 2, width: diameter, height: diameter)
                let path = NSBezierPath(ovalIn: dot)
                if index < dots {
                    NSColor(white: 0.94, alpha: opacity).setFill()
                    path.fill()
                } else {
                    NSColor(white: 0.61, alpha: opacity).setStroke()
                    path.lineWidth = 1.25
                    path.stroke()
                }
            }
            return
        }
        let size = textSize
        let gap: CGFloat = 8
        let width = max(0, bounds.width - gap * 2)
        let overflow = max(0, size.width - width)
        var litWidth: CGFloat = size.width
        if karaoke, let lyric {
            litWidth = wordHighlight?.width(at: playhead)
                ?? size.width * CGFloat(lyric.lineHighlight(at: playhead, until: nextLine))
        }
        let lineElapsed = lyric.map { playhead - $0.time } ?? (drawingMoves ? now - changedAt : 0)
        let shift = karaoke && lyric != nil
            ? karaokeShift(litWidth: litWidth, visibleWidth: width, overflow: overflow)
            : min(overflow, max(0, lineElapsed - 0.8) * 33)
        let x = overflow > 0 ? gap - shift : (bounds.width - size.width) / 2
        let origin = NSPoint(x: x, y: (bounds.height - size.height) / 2)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: gap, y: 0, width: width, height: bounds.height)).addClip()
        if litWidth < size.width {
            dim.draw(at: origin)
            if litWidth > 0 {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: NSRect(x: x, y: 0, width: litWidth, height: bounds.height)).addClip()
                bright.draw(at: origin)
                NSGraphicsContext.restoreGraphicsState()
            }
        } else {
            bright.draw(at: origin)
        }
        if overflow > 0 {
            let fade = NSGradient(starting: .black, ending: .clear)
            if shift > 0 {
                fade?.draw(in: NSRect(x: gap, y: 0, width: 12, height: bounds.height), angle: 0)
            }
            if shift < overflow {
                fade?.draw(in: NSRect(x: bounds.width - gap - 12, y: 0, width: 12, height: bounds.height), angle: 180)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class LyricsApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // The hardware screenshot is 2008 pixels at 2× on this MacBook Pro.
    private let rowWidth: CGFloat = 1004
    private let stripWidth: CGFloat = 232
    private let centerOffsetKey = "LyricCenterOffset"
    private var lyricCenterOffset: Int { UserDefaults.standard.object(forKey: centerOffsetKey) as? Int ?? -12 }
    private var calibrationOffset: Int?
    private var calibrationMarker: NSView?
    private let barID = NSTouchBarItem.Identifier("local.touchbar-lyrics.current")
    private let reader = NetEaseState<Playback>(marker: "lastPlaying", maxEncodedLength: 1_024) { $0.id != nil }
    private let modeReader = NetEaseState<PlayerModeRecord>(marker: "playingInfo", maxEncodedLength: 87_384) {
        ["playOrder", "playCycle", "playOneCycle", "playRandom", "playAi", "playFm"].contains($0.playingMode)
    }
    private let display = LyricLine()
    private var playButton: PlaybackButton?
    private var muteButton: PlaybackButton?
    private var lowerVolumeButton: PlaybackButton?
    private var raiseVolumeButton: PlaybackButton?
    private var demoVolume: Float = 0.5
    private var lastAudibleVolume: Float?
    private var likeButton: PlaybackButton?
    private var modeButton: PlaybackButton?
    private var musicOptions: NSView?
    private var musicOptionsArrow: NSButton?
    private var playbackStrip: NSView?
    private var showsMusicOptions = false
    private var controls: NSView?
    private var switchingControls = false
    private let expandedControlMotionDuration = 0.29
    private let stripArrowWidth: CGFloat = 16
    private lazy var controlIndicator = ControlIndicator()
    private var automaticKeyboardBacklightItem: NSMenuItem?
    private var builtInScreenMenuItem: NSMenuItem?
    private var disabledBuiltInScreen: CGDirectDisplayID?
    private var builtInScreenButton: PlaybackButton?
    private var externalScreensMenuItem: NSMenuItem?
    private var externalScreensButton: PlaybackButton?
    private var disabledExternalScreens: [NSNumber] = []
    private var restoringExternalScreens = false
    private var restoreDisplaysHotKey: EventHotKeyRef?
    private var restoreDisplaysHandler: EventHandlerRef?
    private lazy var status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var statusLine: NSMenuItem?
    private var trackMenuItem: NSMenuItem?
    private var refreshMenuItem: NSMenuItem?
    private var sourceChoices: [NSMenuItem] = []
    private var lyricsOffsetItem: NSMenuItem?
    private var clearOverrideItem: NSMenuItem?
    private var timeline: VerseTimeline?
    private let preferenceKey = "LyricTrackOffsets"
    private let cueKey = "KaraokeEntryCue"
    private var offsetTenths = 0
    private var localLyrics: [Lyric]?
    private var lyricsFailure: String?
    private var lyricsRequestRevision = 0
    private var musicPermissionStatus: OSStatus?
    private var netEaseRunning = false
    private var musicRunning = false
    private var lastNetEaseTrackCommand = -Double.infinity
    private var previewApp: LyricsApp?
    private var previewWindow: NSWindow?
    private var panel: NSTouchBar?
    private var touchBarAvailable = true
    private var timer: Timer?
    private var netEaseTimer: Timer?
    private var signals: [DispatchSourceSignal] = []
    private var request: URLSessionDataTask?
    private var currentID: String?
    private var encryptedState: Data?
    private var netEaseTrack: Playback?
    private var netEaseMenuPlaying: Bool?
    private enum Player: String {
        case netEase = "网易云", music = "Apple Music"
    }
    private var player: Player = .netEase
    private var preferredPlayer: Player?
    private struct MusicSnapshot {
        let id: String
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let position: Double
        let playing: Bool
        let liked: Bool?
        let mode: PlayMode?
        let embeddedLyrics: String?
        let sampledAt = ProcessInfo.processInfo.systemUptime

        init?(_ data: [String: Any]) {
            guard let id = data["id"] as? String, let title = data["title"] as? String,
                  let duration = data["duration"] as? Double, let position = data["position"] as? Double,
                  duration.isFinite, position.isFinite, position >= 0 else { return nil }
            self.id = id
            self.title = title
            artist = data["artist"] as? String ?? ""
            album = data["album"] as? String ?? ""
            self.duration = duration
            self.position = position
            playing = data["playing"] as? Bool ?? false
            liked = data["liked"] as? Bool
            mode = (data["mode"] as? String).flatMap(PlayMode.init(rawValue:))
            embeddedLyrics = data["lyrics"] as? String
        }
    }
    private var music: MusicSnapshot?
    private var musicEmbeddedLyrics = ""
    private var readingMusic = false
    private var lastMusicRead = -Double.infinity
    private var lastPlaybackUpdate = -Double.infinity
    private var musicPermissionRequest = false
    private let musicKey = "AppleMusicEnabled"
    private let onlineLyricsKey = "AppleMusicOnlineLyrics"
    private let overrideNetEaseKey = "AlwaysUseFreeKeyVerseInNetEase"
    private let karaokeKey = "KaraokeMode"
    private var usesKaraoke: Bool {
        if preview { return previewKaraoke }
        return demo ? CommandLine.arguments.contains("--karaoke-demo") : UserDefaults.standard.bool(forKey: karaokeKey)
    }
    private var showsCue: Bool { preview || UserDefaults.standard.object(forKey: cueKey) as? Bool != false }
    private var usesMusic: Bool { UserDefaults.standard.bool(forKey: musicKey) }
    private var usesOnlineLyrics: Bool { UserDefaults.standard.bool(forKey: onlineLyricsKey) }
    private var musicToggle: NSMenuItem?
    private var onlineLyricsToggle: NSMenuItem?
    private var loginToggle: NSMenuItem?
    private var playbackClock = PlaybackClock()
    private var playing: Bool { playbackClock.isRunning }
    private var menuPlaying: Bool?
    private var liked = false
    private var netEaseFavorite: Bool?
    private var requestedFavorite: Bool?
    private var favoriteRequest = 0
    private var favoriteConfirmationDeadline: TimeInterval?
    private var playbackButtonState = PlaybackButtonState()
    private var selectedPlayMode: PlayMode?
    private var requestedPlayMode: PlayMode?
    private var playModeRequest = 0
    private var playModeConfirmationDeadline: TimeInterval?
    private var readingPlayMode = false
    private var lastModeRead = -Double.infinity
    private var lastMenuRead = -Double.infinity
    private var readingPlayerMenu = false
    private enum ControlStripState {
        case releasingLyrics(TimeInterval)
        case waitingForExpanded(TimeInterval)
        case expanded
    }
    private var controlStripState: ControlStripState?
    private var controlStripTimer: Timer?
    private var showsExpandedControls = false
    private let playerCommands = DispatchQueue(label: "local.touchbar-lyrics.player-commands")
    private let modeReads = DispatchQueue(label: "local.touchbar-lyrics.mode-reads")
    private enum Adjustment { case brightness, volume }
    private var adjustment: Adjustment?
    private var hidden = false
    private struct SongLyrics {
        var ordinary: [Lyric] = []
        var wordTimed: [Lyric] = []
        var source: String?

        func lines(karaoke: Bool) -> [Lyric] {
            if !wordTimed.isEmpty && (karaoke || ordinary.isEmpty) { return wordTimed }
            return ordinary
        }
    }
    private var songLyrics = SongLyrics()
    private var cache: [String: SongLyrics] = [:]
    private var lyricsAttempted = false
    private var lastStateRead = 0.0
    private let preview: Bool
    private var previewKaraoke = true
    private var demo: Bool { preview || CommandLine.arguments.contains("--demo") }

    init(preview: Bool = false) {
        self.preview = preview
        super.init()
    }

    private var activeLyrics: [Lyric] { localLyrics ?? songLyrics.lines(karaoke: usesKaraoke) }
    private var hasLocalOverride: Bool { localLyrics != nil }
    private var targetPlayer: Player { preferredPlayer ?? player }

    private enum PlayMode: String {
        case order = "playOrder"
        case repeatAll = "playCycle"
        case repeatOne = "playOneCycle"
        case shuffle = "playRandom"
        case heartbeat = "playAi"
        case privateFM = "playFm"

        var next: Self? {
            switch self {
            case .order, .heartbeat: .repeatAll
            case .repeatAll: .repeatOne
            case .repeatOne: .shuffle
            case .shuffle: .order
            case .privateFM: nil
            }
        }

        var title: String {
            switch self {
            case .order: "顺序播放"
            case .repeatAll: "列表循环"
            case .repeatOne: "单曲循环"
            case .shuffle: "随机播放"
            case .heartbeat: "心动模式"
            case .privateFM: "私人漫游"
            }
        }

        var symbol: String {
            switch self {
            case .order: "list.number"
            case .repeatAll: "repeat"
            case .repeatOne: "repeat.1"
            case .shuffle: "shuffle"
            case .heartbeat: "heart.circle"
            case .privateFM: "radio"
            }
        }

        var command: LyricsPlayerCommand? {
            switch self {
            case .order: .order
            case .repeatAll: .repeatAll
            case .repeatOne: .repeatOne
            case .shuffle: .shuffle
            case .heartbeat, .privateFM: nil
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        status.button?.image = lyricsMenuIcon()
        status.button?.imagePosition = .imageOnly
        status.button?.toolTip = "FreeKey Verse"
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusLine = menu.addItem(withTitle: "正在读取播放器…", action: nil, keyEquivalent: "")
        statusLine?.isEnabled = false
        let sourceItem = menu.addItem(withTitle: "跟随播放器", action: nil, keyEquivalent: "")
        let sourceMenu = NSMenu()
        sourceMenu.autoenablesItems = false
        for (index, title) in ["自动切换", "仅跟随网易云", "仅跟随 Apple Music"].enumerated() {
            let item = sourceMenu.addItem(withTitle: title, action: #selector(choosePlayer(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            sourceChoices.append(item)
        }
        sourceItem.submenu = sourceMenu
        refreshMenuItem = menu.addItem(withTitle: "刷新状态", action: #selector(refreshStatus(_:)), keyEquivalent: "")
        refreshMenuItem?.target = self
        let trackItem = menu.addItem(withTitle: "当前歌曲的歌词设置", action: nil, keyEquivalent: "")
        trackMenuItem = trackItem
        let trackMenu = NSMenu()
        trackMenu.autoenablesItems = false
        lyricsOffsetItem = trackMenu.addItem(withTitle: "歌词时间：未调整", action: nil, keyEquivalent: "")
        lyricsOffsetItem?.isEnabled = false
        for (title, tenths) in [("歌词提前 0.1 秒", 1), ("歌词延后 0.1 秒", -1), ("恢复原始歌词时间", 0)] {
            let item = trackMenu.addItem(withTitle: title, action: #selector(changeLyricOffset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tenths
        }
        trackMenu.addItem(.separator())
        trackMenu.addItem(withTitle: "使用本地歌词文件（LRC）…", action: #selector(chooseLocalLyrics), keyEquivalent: "").target = self
        clearOverrideItem = trackMenu.addItem(withTitle: "移除本地歌词覆盖", action: #selector(clearLocalLyrics), keyEquivalent: "")
        clearOverrideItem?.target = self
        trackItem.submenu = trackMenu
        menu.addItem(.separator())
        menu.addItem(withTitle: "显示 Touch Bar 歌词栏", action: #selector(reopenPanel), keyEquivalent: "").target = self
        menu.addItem(withTitle: "打开完整 macOS 控制栏", action: #selector(showNativeControlStrip), keyEquivalent: "").target = self
        builtInScreenMenuItem = menu.addItem(withTitle: "关闭内建屏", action: #selector(toggleBuiltInScreen), keyEquivalent: "")
        builtInScreenMenuItem?.target = self
        externalScreensMenuItem = menu.addItem(withTitle: "关闭外接屏", action: #selector(toggleExternalScreens), keyEquivalent: "")
        externalScreensMenuItem?.target = self
        let restoreScreensItem = menu.addItem(withTitle: "恢复显示屏", action: #selector(restoreDisplays), keyEquivalent: "")
        restoreScreensItem.target = self
        restoreScreensItem.isEnabled = !demo
        if !demo && registerRestoreDisplaysHotKey() {
            restoreScreensItem.keyEquivalent = "0"
            restoreScreensItem.keyEquivalentModifierMask = [.control, .option, .command]
        }
        automaticKeyboardBacklightItem = menu.addItem(withTitle: "自动调节键盘背光",
                                                     action: #selector(toggleAutomaticKeyboardBacklight),
                                                     keyEquivalent: "")
        automaticKeyboardBacklightItem?.target = self
        menu.addItem(withTitle: "校准歌词居中位置…", action: #selector(startCalibration), keyEquivalent: "").target = self
        menu.addItem(withTitle: "隐藏 Touch Bar 歌词栏", action: #selector(hidePanel), keyEquivalent: "").target = self
        menu.addItem(withTitle: "在桌面预览 Touch Bar…", action: #selector(openPreview), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let karaoke = menu.addItem(withTitle: "KTV 跟唱模式", action: #selector(toggleKaraoke), keyEquivalent: "")
        karaoke.target = self
        karaoke.state = usesKaraoke ? .on : .off
        let cue = menu.addItem(withTitle: "KTV 开唱倒计时（五点）", action: #selector(toggleCue(_:)), keyEquivalent: "")
        cue.target = self
        cue.state = showsCue ? .on : .off
        let override = menu.addItem(withTitle: "网易云前台也由 FreeKey Verse 显示", action: #selector(toggleNetEaseOverride), keyEquivalent: "")
        override.target = self
        override.state = UserDefaults.standard.bool(forKey: overrideNetEaseKey) ? .on : .off
        musicToggle = menu.addItem(withTitle: "接入 Apple Music", action: #selector(toggleMusic), keyEquivalent: "")
        musicToggle?.target = self
        onlineLyricsToggle = menu.addItem(withTitle: "为 Apple Music 联网匹配歌词（LRCLIB）", action: #selector(toggleOnlineLyrics), keyEquivalent: "")
        onlineLyricsToggle?.target = self
        updateMusicMenu()
        loginToggle = menu.addItem(withTitle: "登录 Mac 时启动", action: #selector(toggleLogin), keyEquivalent: "")
        loginToggle?.target = self
        updateLoginMenu()
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 FreeKey Verse", action: #selector(quit), keyEquivalent: "q").target = self
        status.menu = menu
        updateScreenControls()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenConfigurationChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(screenWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeAppChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        if demo {
            let ordinary = parseLRC("[00:00.00]晚风轻轻掠过窗边\n[00:06.00]一张旧车票藏在书里，晚风把路灯和远去的列车轻轻吹到了窗边\n[00:16.00]慢慢等它走远")
            let precise = parseYRC("[0,6000](0,650,0)晚风(700,500,0)轻轻(1800,800,0)掠过(2800,2800,0)窗边")
            songLyrics = SongLyrics(ordinary: ordinary, wordTimed: precise + ordinary.dropFirst())
            playbackClock.reset(to: 0, at: ProcessInfo.processInfo.systemUptime, running: true)
            selectedPlayMode = .repeatAll
            openPanel()
            if CommandLine.arguments.contains("--calibrate") {
                startCalibration()
            } else if CommandLine.arguments.contains("--control-strip") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.showNativeControlStrip()
                }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in self?.tick() }
        if !demo {
            let controlsTimer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in self?.syncPlayerControls() }
            controlsTimer.tolerance = 0.02
            netEaseTimer = controlsTimer
            RunLoop.main.add(controlsTimer, forMode: .common)
        }
        tick()
        if CommandLine.arguments.contains("--preview") { openPreview() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateScreenControls()
        updateAutomaticKeyboardBacklightMenu()
        let selected = preferredPlayer.map { $0 == .netEase ? 1 : 2 } ?? 0
        for item in sourceChoices { item.state = item.tag == selected ? .on : .off }
        trackMenuItem?.isEnabled = currentID != nil
        clearOverrideItem?.isEnabled = hasLocalOverride
        lyricsOffsetItem?.title = offsetTenths == 0 ? "歌词时间：未调整"
            : String(format: "歌词时间：%@ %.1f 秒", offsetTenths > 0 ? "提前" : "延后", abs(Double(offsetTenths) / 10))
        statusLine?.title = playerStatus()
        if refreshMenuItem?.isEnabled == true && refreshMenuItem?.title.contains("已读回") != true &&
            refreshMenuItem?.title.contains("未读到") != true {
            refreshMenuItem?.title = "刷新状态（\(targetPlayer.rawValue)）"
        }
    }

    private func playerStatus() -> String {
        if targetPlayer == .music {
            if !usesMusic { return "Apple Music · 请先开启接入" }
            if !musicRunning { return "Apple Music · 播放器未打开" }
            if musicPermissionStatus == -1743 || musicPermissionStatus == -1744 {
                return "Apple Music · 请检查系统「自动化」授权"
            }
            if currentID == nil { return "Apple Music · 请在播放器选择一首歌" }
        } else {
            if !netEaseRunning {
                return preferredPlayer == nil && !musicRunning ? "播放器未连接 · 请打开网易云或 Apple Music"
                    : "网易云 · 播放器未连接"
            }
            if currentID == nil { return "网易云 · 等待播放器报告歌名" }
            if !AXIsProcessTrusted() { return "网易云 · 播放控制需「辅助功能」授权" }
        }
        let source: String
        if hasLocalOverride { source = "本地 LRC" }
        else if !activeLyrics.isEmpty {
            source = usesKaraoke && !songLyrics.wordTimed.isEmpty ? "逐词歌词" : songLyrics.source ?? "同步歌词"
        } else if let lyricsFailure { source = lyricsFailure }
        else if request != nil { source = "已连接 · 正在匹配歌词" }
        else if targetPlayer == .music && !usesOnlineLyrics { source = "没有本地同步歌词 · 可指定 LRC" }
        else { source = "已连接 · 未找到同步歌词" }
        return "\(targetPlayer.rawValue) · \(source)"
    }

    @objc private func choosePlayer(_ item: NSMenuItem) {
        preferredPlayer = item.tag == 1 ? .netEase : item.tag == 2 ? .music : nil
        lastMusicRead = -.infinity
        let now = ProcessInfo.processInfo.systemUptime
        updatePlayback(at: now)
        renderLyrics(at: now)
        syncPlayerControls()
        if refreshMenuItem?.isEnabled == true { refreshMenuItem?.title = "刷新状态（\(targetPlayer.rawValue)）" }
    }

    @objc private func toggleCue(_ item: NSMenuItem) {
        UserDefaults.standard.set(!showsCue, forKey: cueKey)
        item.state = showsCue ? .on : .off
        renderLyrics(at: ProcessInfo.processInfo.systemUptime)
    }

    @objc private func changeLyricOffset(_ item: NSMenuItem) {
        guard let currentID else { return }
        offsetTenths = item.tag == 0 ? 0 : min(600, max(-600, offsetTenths + item.tag))
        var offsets = UserDefaults.standard.dictionary(forKey: preferenceKey) as? [String: Int] ?? [:]
        offsets[currentID] = offsetTenths == 0 ? nil : offsetTenths
        UserDefaults.standard.set(offsets, forKey: preferenceKey)
        renderLyrics(at: ProcessInfo.processInfo.systemUptime)
    }

    private func localLyricsURL(for id: String) throws -> URL {
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
            .appendingPathComponent("FreeKey Verse/Local Lyrics", isDirectory: true)
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(key).appendingPathExtension("lrc")
    }

    private func readLocalLyrics(_ url: URL) throws -> (String, [Lyric]) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 512 * 1024
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit else {
            throw CocoaError(.fileReadTooLarge)
        }
        let encodings: [String.Encoding] = [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian]
        for encoding in encodings {
            guard let text = String(data: bytes, encoding: encoding) else { continue }
            let lines = parseLRC(text)
            if lines.contains(where: { !$0.text.isEmpty }) { return (text, lines) }
        }
        if let text = CFStringCreateWithBytes(kCFAllocatorDefault, [UInt8](bytes), bytes.count,
                                            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue), false) {
            let string = text as String
            let lines = parseLRC(string)
            if lines.contains(where: { !$0.text.isEmpty }) { return (string, lines) }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    @objc private func chooseLocalLyrics() {
        guard let id = currentID else { return }
        let picker = NSOpenPanel()
        picker.title = "为当前歌曲选一份带时间轴的 LRC"
        picker.allowedContentTypes = [.init(filenameExtension: "lrc") ?? .plainText]
        NSApp.activate()
        picker.begin { [weak self, weak picker] result in
            guard result == .OK, let self, let file = picker?.url else { return }
            do {
                let (text, lines) = try self.readLocalLyrics(file)
                let destination = try self.localLyricsURL(for: id)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try Data(text.utf8).write(to: destination, options: .atomic)
                if self.currentID == id {
                    self.localLyrics = lines
                    self.renderLyrics(at: ProcessInfo.processInfo.systemUptime)
                }
            } catch {
                self.showMessage("无法使用这份 LRC", "请选择可读取、有时间标签、大小不超过 512 KB 的歌词文件。原来的歌词设置已保留。")
            }
        }
    }

    @objc private func clearLocalLyrics() {
        guard let currentID, hasLocalOverride else { return }
        do {
            try FileManager.default.removeItem(at: localLyricsURL(for: currentID))
            localLyrics = nil
            renderLyrics(at: ProcessInfo.processInfo.systemUptime)
        } catch {
            showMessage("无法移除本地歌词覆盖", error.localizedDescription)
        }
    }

    @objc private func openPreview() {
        if let previewWindow {
            previewWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let model = LyricsApp(preview: true)
        previewApp = model
        let width = rowWidth + 30
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 162),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "FreeKey Verse — Touch Bar 演示"
        window.isReleasedWhenClosed = false
        previewWindow = window
        let content = NSView(frame: CGRect(x: 0, y: 0, width: width, height: 162))
        window.contentView = content
        let shell = NSView(frame: CGRect(x: 11, y: 72, width: rowWidth + 8, height: 48))
        shell.wantsLayer = true
        shell.layer?.backgroundColor = NSColor.black.cgColor
        shell.layer?.cornerRadius = 9
        content.addSubview(shell)
        let row = NSView(frame: CGRect(x: 4, y: 9, width: rowWidth, height: 30))
        shell.addSubview(row)
        model.controls = row
        let caption = NSTextField(labelWithString: "1004 × 30 点实机比例 · 使用当前歌词中轴 · 点击歌词试用进度条")
        caption.frame = CGRect(x: 15, y: 131, width: rowWidth, height: 17)
        caption.textColor = .secondaryLabelColor
        content.addSubview(caption)
        let mode = NSButton(checkboxWithTitle: "KTV 跟唱", target: self, action: #selector(previewMode(_:)))
        mode.state = .on
        mode.frame = CGRect(x: 15, y: 28, width: 105, height: 25)
        content.addSubview(mode)
        let restart = NSButton(title: "重播示范", target: self, action: #selector(restartPreview))
        restart.frame = CGRect(x: 122, y: 27, width: 100, height: 26)
        content.addSubview(restart)
        restartPreview()
        model.timer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak window, weak model] _ in
            if window?.isVisible == true { model?.tick() }
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func previewMode(_ item: NSButton) {
        previewApp?.previewKaraoke = item.state == .on
        previewApp?.tick()
    }

    @objc private func restartPreview() {
        guard let model = previewApp else { return }
        let ordinary = parseLRC("""
        [00:05]晚风轻轻掠过窗边
        [00:09]一张旧车票藏在书里，晚风把路灯和远去的列车轻轻吹到了窗边，而我们还站在原地
        [00:19]
        [00:25]慢慢等它走远
        """)
        let precise = parseYRC("[5000,4000](5000,500,0)晚风(5600,400,0)轻轻(6500,700,0)掠过(7300,1700,0)窗边")
        model.songLyrics = SongLyrics(ordinary: ordinary, wordTimed: precise + ordinary.dropFirst())
        model.playbackClock.reset(to: 0, at: ProcessInfo.processInfo.systemUptime, running: true)
        model.playbackButtonState = PlaybackButtonState()
        model.selectedPlayMode = .repeatAll
        model.timeline = nil
        model.adjustment = nil
        model.showsExpandedControls = false
        model.updateControls()
        model.tick()
    }

    func applicationWillTerminate(_ notification: Notification) {
        restoreBuiltInScreen()
        if !disabledExternalScreens.isEmpty {
            _ = LyricsSetExternalScreensEnabled(disabledExternalScreens, true)
        }
        if let restoreDisplaysHotKey { UnregisterEventHotKey(restoreDisplaysHotKey) }
        if let restoreDisplaysHandler { RemoveEventHandler(restoreDisplaysHandler) }
        timer?.invalidate()
        netEaseTimer?.invalidate()
        stopControlStripTimer()
        request?.cancel()
        dismiss()
    }

    @objc func quit() { NSApp.terminate(nil) }

    @objc private func toggleKaraoke(_ sender: NSMenuItem) {
        guard !demo else { return }
        UserDefaults.standard.set(!usesKaraoke, forKey: karaokeKey)
        sender.state = usesKaraoke ? .on : .off
        tick()
    }

    private func showMessage(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        NSApp.activate()
        alert.runModal()
    }

    @objc private func toggleNetEaseOverride(_ sender: NSMenuItem) {
        let enabled = sender.state != .on
        UserDefaults.standard.set(enabled, forKey: overrideNetEaseKey)
        sender.state = enabled ? .on : .off
        activeAppChanged()
    }

    private func updateMusicMenu() {
        musicToggle?.state = usesMusic ? .on : .off
        onlineLyricsToggle?.state = usesOnlineLyrics ? .on : .off
        onlineLyricsToggle?.isEnabled = usesMusic
    }

    @objc private func toggleMusic() {
        if usesMusic {
            UserDefaults.standard.set(false, forKey: musicKey)
            music = nil
            musicEmbeddedLyrics = ""
            updateMusicMenu()
            tick()
            return
        }
        guard !musicPermissionRequest else { return }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty else {
            showMessage("请先打开「音乐」", "打开 Apple 的「音乐」App 后，再点「接入 Apple Music」。")
            return
        }
        musicPermissionRequest = true
        playerCommands.async { [weak self] in
            let result = LyricsMusicPermission(true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.musicPermissionRequest = false
                if result == noErr {
                    UserDefaults.standard.set(true, forKey: self.musicKey)
                    self.updateMusicMenu()
                    self.refreshMusic()
                } else {
                    NSLog("Music automation request failed (%d)", result)
                    self.showMessage("Apple Music 尚未接入", "请在「系统设置 → 隐私与安全性 → 自动化」允许 FreeKey Verse 控制「音乐」，然后重试。")
                }
            }
        }
    }

    @objc private func toggleOnlineLyrics() {
        UserDefaults.standard.set(!usesOnlineLyrics, forKey: onlineLyricsKey)
        updateMusicMenu()
        if player == .music, let music {
            request?.cancel()
            request = nil
            lyricsRequestRevision += 1
            lyricsFailure = nil
            songLyrics = SongLyrics(ordinary: parseLRC(musicEmbeddedLyrics), source: "本地歌词")
            if songLyrics.ordinary.isEmpty && usesOnlineLyrics { loadMusicLyrics(music) }
            renderLyrics(at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func updateLoginMenu() {
        let state = SMAppService.mainApp.status
        loginToggle?.state = state == .enabled ? .on : state == .requiresApproval ? .mixed : .off
    }

    @objc private func toggleLogin() {
        guard !demo else { return }
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: break
            default: try service.register()
            }
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            showMessage("无法修改登录启动", error.localizedDescription)
        }
        updateLoginMenu()
    }

    @objc func reopenPanel() {
        hidden = false
        showLyrics()
    }

    private func openPanel() {
        guard touchBarAvailable, panel == nil, !hidden,
              calibrationOffset != nil || !netEaseIsFrontmost else { return }
        let content = NSCustomTouchBarItem(identifier: barID)
        let row = NSView(frame: NSRect(x: 0, y: 0, width: rowWidth, height: 30))
        row.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        row.heightAnchor.constraint(equalToConstant: 30).isActive = true
        controls = row
        updateControls()
        content.view = row
        let bar = NSTouchBar()
        bar.templateItems = [content]
        bar.defaultItemIdentifiers = [barID]
        bar.principalItemIdentifier = barID
        touchBarAvailable = LyricsShowBar(bar)
        if touchBarAvailable {
            panel = bar
            if showsMusicOptions { refreshFavorite() }
        }
    }

    @objc func hidePanel() {
        hidden = true
        controlStripState = nil
        calibrationOffset = nil
        dismiss()
    }

    @objc private func showNativeControlStrip() {
        if preview { return }
        guard controlStripState == nil else { return }
        hidden = false
        dismiss()
        controlStripState = .releasingLyrics(ProcessInfo.processInfo.systemUptime + 0.35)
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in self?.advanceControlStrip() }
        controlStripTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func openNativeControls(_ sender: PlaybackButton) {
        guard !preview else { sender.acknowledgePress(); return }
        afterControlFlash(sender) { [weak self] in self?.showNativeControlStrip() }
    }

    @objc private func showExpandedControls(_ sender: NSButton) {
        switchExpandedControls(to: true, from: sender)
    }

    @objc private func closeExpandedControls(_ sender: NSButton) {
        switchExpandedControls(to: false, from: sender)
    }

    private func switchExpandedControls(to expanded: Bool, from sender: NSButton) {
        afterControlFlash(sender) { [self] in
            guard let row = controls else { return }
            let outgoing = ControlTransitionView(frame: row.bounds)
            outgoing.wantsLayer = true
            outgoing.subviews = row.subviews

            showsExpandedControls = expanded
            updateControls()
            if !expanded { renderLyrics(at: ProcessInfo.processInfo.systemUptime) }
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                switchingControls = false
                return
            }

            let incoming = ControlTransitionView(frame: row.bounds)
            incoming.wantsLayer = true
            incoming.subviews = row.subviews
            row.wantsLayer = true
            row.layer?.masksToBounds = true
            let expandedPage = expanded ? incoming : outgoing
            expandedPage.layer?.backgroundColor = NSColor.black.cgColor
            row.addSubview(expanded ? outgoing : incoming)
            row.addSubview(expandedPage)

            let arrow = CGRect(x: row.bounds.maxX - stripWidth, y: 0,
                               width: stripArrowWidth, height: row.bounds.height)
            let collapsedPath = CGPath(rect: arrow, transform: nil)
            let expandedPath = CGPath(rect: row.bounds, transform: nil)
            let mask = CAShapeLayer()
            mask.frame = row.bounds
            mask.path = expanded ? expandedPath : collapsedPath
            expandedPage.layer?.mask = mask

            let reveal = CABasicAnimation(keyPath: "path")
            reveal.fromValue = expanded ? collapsedPath : expandedPath
            reveal.toValue = mask.path
            reveal.duration = expandedControlMotionDuration
            reveal.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak row] in
                guard let self, let row, self.controls === row else { return }
                if incoming.superview === row {
                    row.subviews = incoming.subviews
                }
                self.switchingControls = false
            }
            mask.add(reveal, forKey: "controlReveal")
            CATransaction.commit()
        }
    }

    private func afterControlFlash(_ sender: NSButton, perform change: @escaping () -> Void) {
        guard !switchingControls, let row = controls else { return }
        switchingControls = true
        sender.wantsLayer = true
        sender.layer?.cornerRadius = 6
        let flash = CABasicAnimation(keyPath: "backgroundColor")
        flash.fromValue = NSColor(white: 1, alpha: 0.30).cgColor
        flash.toValue = sender.layer?.backgroundColor ?? NSColor.clear.cgColor
        flash.duration = 0.11
        flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
        sender.layer?.add(flash, forKey: "pressHighlight")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak row, weak sender] in
            guard let self, let row, self.controls === row else { return }
            guard sender?.isDescendant(of: row) == true else {
                self.switchingControls = false
                return
            }
            change()
        }
    }

    private func animateControls(duration: TimeInterval, _ change: () -> Void,
                                 completion: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            change()
        } completionHandler: {
            completion()
        }
    }

    private func stopControlStripTimer() {
        controlStripTimer?.invalidate()
        controlStripTimer = nil
    }

    @objc private func showLyrics() {
        controlStripState = nil
        calibrationOffset = nil
        dismiss()
        openPanel()
        tick()
    }

    private var netEaseIsFrontmost: Bool {
        !demo && !UserDefaults.standard.bool(forKey: overrideNetEaseKey) && player == .netEase &&
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.netease.163music"
    }

    @objc private func activeAppChanged() {
        updateLoginMenu()
        refreshPlayerMenu()
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Music" {
            refreshMusic()
        }
        if netEaseIsFrontmost && calibrationOffset == nil {
            controlStripState = nil
            if panel != nil { dismiss() }
        } else {
            tick()
        }
    }

    @objc private func startCalibration() {
        hidden = false
        controlStripState = nil
        calibrationOffset = lyricCenterOffset
        dismiss()
        openPanel()
    }

    @objc private func moveCenterLeft() { moveCenter(by: -2) }
    @objc private func moveCenterRight() { moveCenter(by: 2) }

    private func moveCenter(by delta: Int) {
        guard let offset = calibrationOffset else { return }
        let adjusted = min(40, max(-40, offset + delta))
        calibrationOffset = adjusted
        calibrationMarker?.frame.origin.x = rowWidth / 2 + CGFloat(adjusted) - 1
    }

    @objc private func saveCalibration() {
        if !demo, let offset = calibrationOffset { UserDefaults.standard.set(offset, forKey: centerOffsetKey) }
        showLyrics()
    }

    private func renderCalibration(offset: Int, in row: NSView) {
        let marker = NSView(frame: CGRect(x: rowWidth / 2 + CGFloat(offset) - 1, y: 3, width: 2, height: 24))
        marker.wantsLayer = true
        marker.layer?.backgroundColor = NSColor.white.cgColor
        row.addSubview(marker)
        calibrationMarker = marker

        let left = button("arrow.left", label: "中轴左移",
                          frame: CGRect(x: 310, y: 0, width: 72, height: 30), action: #selector(moveCenterLeft))
        let right = button("arrow.right", label: "中轴右移",
                           frame: CGRect(x: 622, y: 0, width: 72, height: 30), action: #selector(moveCenterRight))
        row.addSubview(left)
        row.addSubview(right)
        for (title, x, action): (String, CGFloat, Selector) in [
            ("取消", 80, #selector(showLyrics)), ("保存", 852, #selector(saveCalibration)),
        ] {
            let control = NSButton(title: title, target: self, action: action)
            control.frame = CGRect(x: x, y: 0, width: 72, height: 30)
            row.addSubview(control)
        }
    }

    private func button(_ icon: String, label: String, frame: NSRect, action: Selector) -> NSButton {
        let control = NSButton(title: "", target: self, action: action)
        control.image = NSImage(systemSymbolName: icon, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        control.setAccessibilityLabel(label)
        control.imagePosition = .imageOnly
        control.isBordered = false
        control.wantsLayer = true
        control.layer?.backgroundColor = NSColor(white: 0.21, alpha: 1).cgColor
        control.layer?.cornerRadius = 6
        control.contentTintColor = .white
        control.frame = frame
        return control
    }

    private func updateControls() {
        guard let row = controls else { return }
        row.subviews = []
        builtInScreenButton = nil
        externalScreensButton = nil
        playButton = nil
        muteButton = nil
        lowerVolumeButton = nil
        raiseVolumeButton = nil
        likeButton = nil
        modeButton = nil
        playbackStrip = nil
        musicOptionsArrow = nil
        musicOptions = nil
        if let calibrationOffset {
            renderCalibration(offset: calibrationOffset, in: row)
            return
        }
        if let adjustment {
            renderAdjustment(adjustment, in: row)
            return
        }
        if showsExpandedControls {
            renderExpandedControls(in: row)
            return
        }
        if let timeline {
            row.addSubview(timeline)
            row.addSubview(button("xmark", label: "返回歌词",
                                  frame: CGRect(x: rowWidth - 43, y: 0, width: 43, height: 30),
                                  action: #selector(closeTimeline)))
            return
        }
        let leftStrip = controlStrip(at: 0, separators: [70, 142, 214, 258, 302], in: row)
        playbackStrip = leftStrip
        let items: [(String, String, CGFloat, CGFloat, Selector)] = [
            ("backward.end.fill", "上一首", 0, 70, #selector(previousTrack(_:))),
            ("play.fill", "播放", 72, 70, #selector(togglePlayback(_:))),
            ("forward.end.fill", "下一首", 144, 70, #selector(nextTrack(_:))),
        ]
        for (icon, label, x, width, action) in items {
            let control = PlaybackButton(symbol: icon, label: label,
                                         frame: CGRect(x: x, y: 0, width: width, height: 30),
                                         target: self, action: action)
            leftStrip.addSubview(control)
            if action == #selector(togglePlayback(_:)) { playButton = control }
        }
        let optionsArrow = button("chevron.right", label: "展开音乐选项",
                                  frame: CGRect(x: 216, y: 0, width: 16, height: 30),
                                  action: #selector(toggleMusicOptions(_:)))
        makeStripButton(optionsArrow, symbol: "Chevron", flip: true)
        leftStrip.addSubview(optionsArrow)
        musicOptionsArrow = optionsArrow
        let options = NSView(frame: CGRect(x: 216, y: 0, width: 104, height: 30))
        let like = PlaybackButton(symbol: "heart", label: "喜欢歌曲",
                                   frame: CGRect(x: 0, y: 0, width: 42, height: 30),
                                   target: self, action: #selector(likeTrack(_:)))
        let mode = PlaybackButton(symbol: "repeat", label: "播放模式",
                                   frame: CGRect(x: 44, y: 0, width: 42, height: 30),
                                   target: self, action: #selector(cyclePlayMode(_:)))
        let closeOptions = button("chevron.left", label: "收起音乐选项",
                                   frame: CGRect(x: 88, y: 0, width: 16, height: 30),
                                   action: #selector(toggleMusicOptions(_:)))
        makeStripButton(closeOptions, symbol: "Chevron")
        options.addSubview(like)
        options.addSubview(mode)
        options.addSubview(closeOptions)
        leftStrip.addSubview(options)
        musicOptions = options
        likeButton = like
        modeButton = mode
        updatePlayerGlyphs()
        display.target = self
        display.action = #selector(openTimeline)
        display.isBordered = false
        row.addSubview(display)
        updateMusicOptions()

        let strip = controlStrip(at: rowWidth - stripWidth, separators: [16, 88, 160], in: row)
        let system: [(String, String, String, CGFloat, Selector, Bool)] = [
            ("Brightness", "sun.max", "内建屏亮度", 18, #selector(showBrightness), LyricsReadBrightness() >= 0),
            ("Volume", "speaker.fill", "系统音量", 90, #selector(showVolume), LyricsReadVolume() >= 0),
        ]
        for (symbol, fallback, title, x, action, enabled) in system {
            let control = button(fallback, label: title,
                                 frame: CGRect(x: x, y: 0, width: 70, height: 30), action: action)
            makeStripButton(control, symbol: symbol)
            control.isEnabled = enabled || demo
            strip.addSubview(control)
        }
        let mute = PlaybackButton(symbol: "speaker.wave.2.fill", label: "声音开启，点按静音",
                                   frame: CGRect(x: 162, y: 0, width: 70, height: 30),
                                   target: self, action: #selector(toggleMute(_:)))
        strip.addSubview(mute)
        muteButton = mute
        refreshVolumeControls()
        let right = button("chevron.left", label: "展开常用控制",
                           frame: CGRect(x: 0, y: 0, width: stripArrowWidth, height: 30),
                           action: #selector(showExpandedControls(_:)))
        makeStripButton(right, symbol: "Chevron")
        strip.addSubview(right)
    }

    private func renderExpandedControls(in row: NSView) {
        let close = NSButton(title: "", target: self, action: #selector(closeExpandedControls(_:)))
        close.image = resolvedSymbol("xmark.circle.fill", color: NSColor(white: 0.8, alpha: 1), pointSize: 22)
        close.setAccessibilityLabel("返回歌词")
        close.isBordered = false
        (close.cell as? NSButtonCell)?.highlightsBy = []
        close.frame = CGRect(x: 0, y: 0, width: 64, height: 30)
        row.addSubview(close)

        let canChangeBrightness = LyricsReadBrightness() >= 0
        let canChangeVolume = LyricsReadVolume() >= 0
        let canChangeBacklight = LyricsReadKeyboardBrightness() >= 0
        let controls: [(String, String, Selector, Bool)] = [
            ("sun.min", "降低亮度", #selector(lowerBrightness(_:)), canChangeBrightness),
            ("sun.max", "提高亮度", #selector(raiseBrightness(_:)), canChangeBrightness),
            ("laptopcomputer", "关闭内建屏", #selector(pressBuiltInScreenButton(_:)), true),
            ("display", "关闭外接屏", #selector(pressExternalScreensButton(_:)), true),
            ("rectangle.3.group", "调度中心", #selector(openMissionControl(_:)), missionControlURL != nil),
            ("square.grid.3x3", "应用列表", #selector(openAppGrid(_:)), appGridURL != nil),
            ("light.min", "降低键盘背光", #selector(lowerKeyboardBrightness(_:)), canChangeBacklight),
            ("light.max", "提高键盘背光", #selector(raiseKeyboardBrightness(_:)), canChangeBacklight),
            ("backward.fill", "上一首", #selector(previousTrack(_:)), true),
            ("play.fill", "播放", #selector(togglePlayback(_:)), true),
            ("forward.fill", "下一首", #selector(nextTrack(_:)), true),
            ("speaker.wave.2.fill", "声音开启，点按静音", #selector(toggleMute(_:)), true),
            ("minus", "降低音量", #selector(lowerVolume(_:)), canChangeVolume),
            ("plus", "提高音量", #selector(raiseVolume(_:)), canChangeVolume),
            ("rectangle.bottomthird.inset.filled", "打开完整 macOS 控制栏", #selector(openNativeControls(_:)), !preview),
        ]
        let gap: CGFloat = 4
        let groupBreaks = [4, 8, 11, 14]
        let extraGroupGap: CGFloat = 6
        let margins = CGFloat(controls.count + 1) * gap + CGFloat(groupBreaks.count) * extraGroupGap
        let width = (rowWidth - close.frame.width - margins) / CGFloat(controls.count)
        var x = close.frame.maxX + gap
        for (index, item) in controls.enumerated() {
            let (icon, label, action, enabled) = item
            if groupBreaks.contains(index) { x += extraGroupGap }
            let isVolumeStep = action == #selector(lowerVolume(_:)) || action == #selector(raiseVolume(_:))
            // Align the image center to a physical pixel on the 2× Touch Bar.
            let frame = isVolumeStep
                ? CGRect(x: (x * 2).rounded() / 2, y: 0, width: width.rounded(), height: 30)
                : CGRect(x: x, y: 0, width: width, height: 30)
            let control = PlaybackButton(symbol: icon, label: label, frame: frame, target: self, action: action)
            control.isEnabled = enabled || preview
            row.addSubview(control)
            if action == #selector(togglePlayback(_:)) { playButton = control }
            if action == #selector(toggleMute(_:)) { muteButton = control }
            if action == #selector(lowerVolume(_:)) { lowerVolumeButton = control }
            if action == #selector(raiseVolume(_:)) { raiseVolumeButton = control }
            if action == #selector(pressBuiltInScreenButton(_:)) { builtInScreenButton = control }
            if action == #selector(pressExternalScreensButton(_:)) { externalScreensButton = control }
            x += width + gap
        }
        refreshVolumeControls()
        updateScreenControls()
        updatePlayerGlyphs()
    }

    private func registerRestoreDisplaysHotKey() -> Bool {
        let signature: OSType = 0x46564D43
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let result = GetEventParameter(event, OSType(kEventParamDirectObject), OSType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard result == noErr, identifier.signature == 0x46564D43, identifier.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            Unmanaged<LyricsApp>.fromOpaque(context).takeUnretainedValue().restoreDisplays()
            return noErr
        }, 1, &event, context, &restoreDisplaysHandler)
        guard result == noErr else { return false }
        return RegisterEventHotKey(UInt32(kVK_ANSI_0), UInt32(controlKey | optionKey | cmdKey),
                                   EventHotKeyID(signature: signature, id: 1), target, 0, &restoreDisplaysHotKey) == noErr
    }

    @objc private func restoreDisplays() {
        restoreBuiltInScreen()
        beginExternalScreenRestore()
        updateScreenControls()
    }

    private func restoreBuiltInScreen() {
        if let display = disabledBuiltInScreen, LyricsSetBuiltInScreenEnabled(display, true) {
            disabledBuiltInScreen = nil
        }
    }

    private func beginExternalScreenRestore() {
        guard !restoringExternalScreens, !disabledExternalScreens.isEmpty else { return }
        restoringExternalScreens = true
        attemptExternalScreenRestore(remaining: 4)
    }

    private func attemptExternalScreenRestore(remaining: Int) {
        disabledExternalScreens.removeAll { CGDisplayIsOnline($0.uint32Value) == 1 }
        if !disabledExternalScreens.isEmpty, remaining > 0 {
            _ = LyricsSetExternalScreensEnabled(disabledExternalScreens, true)
            disabledExternalScreens.removeAll { CGDisplayIsOnline($0.uint32Value) == 1 }
        }
        if disabledExternalScreens.isEmpty {
            restoringExternalScreens = false
        } else if remaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.attemptExternalScreenRestore(remaining: remaining - 1)
            }
        } else {
            restoringExternalScreens = false
        }
        updateScreenControls()
    }

    private func updateScreenControls() {
        let display = disabledBuiltInScreen ?? LyricsBuiltInScreen()
        let available = !demo && display != 0 && LyricsCanSwitchBuiltInScreen()
        let online = display != 0 && CGDisplayIsOnline(display) == 1
        let title = online || display == 0 ? "关闭内建屏" : "打开内建屏"
        let external = LyricsExternalScreens()
        let enabled = available && (!online || !external.isEmpty || restoreDisplaysHotKey != nil)
        builtInScreenMenuItem?.title = title
        builtInScreenMenuItem?.isEnabled = enabled
        builtInScreenButton?.setGlyph(online ? "laptopcomputer" : "laptopcomputer.slash", label: title)
        builtInScreenButton?.isEnabled = enabled

        let restoring = !disabledExternalScreens.isEmpty
        let hasExternalScreen = !external.isEmpty
        let externalTitle = restoringExternalScreens ? "正在打开外接屏…" :
            (restoring ? "打开外接屏" : (hasExternalScreen ? "关闭外接屏" : "未检测到外接屏"))
        let externalEnabled = !demo && LyricsCanSwitchBuiltInScreen()
            && (restoring || (hasExternalScreen && (online || restoreDisplaysHotKey != nil)))
        externalScreensMenuItem?.title = externalTitle
        externalScreensMenuItem?.isEnabled = externalEnabled
        externalScreensButton?.setGlyph(restoring ? "rectangle.on.rectangle.slash" : "display",
                                        label: externalTitle,
                                        color: externalEnabled ? .white : NSColor(white: 0.48, alpha: 1))
        externalScreensButton?.isEnabled = externalEnabled
    }

    @objc private func screenConfigurationChanged() {
        if let display = disabledBuiltInScreen, CGDisplayIsOnline(display) == 1 {
            disabledBuiltInScreen = nil
        }
        updateControls()
        updateScreenControls()
    }

    @objc private func toggleBuiltInScreen() {
        guard !demo else { return }
        let display = disabledBuiltInScreen ?? LyricsBuiltInScreen()
        guard display != 0 else { return }
        let enable = CGDisplayIsOnline(display) == 0
        guard enable || !LyricsExternalScreens().isEmpty || restoreDisplaysHotKey != nil else { return }
        guard LyricsSetBuiltInScreenEnabled(display, enable) else {
            showMessage("内建屏未切换", "macOS 没有完成显示器切换。")
            return
        }
        disabledBuiltInScreen = enable ? nil : display
        updateControls()
        updateScreenControls()
    }

    @objc private func pressBuiltInScreenButton(_ sender: PlaybackButton) {
        sender.acknowledgePress()
        toggleBuiltInScreen()
    }

    @objc private func pressExternalScreensButton(_ sender: PlaybackButton) {
        sender.acknowledgePress()
        toggleExternalScreens()
    }

    @objc private func toggleExternalScreens() {
        guard !demo, !restoringExternalScreens else { return }
        if !disabledExternalScreens.isEmpty {
            beginExternalScreenRestore()
            return
        }
        let displays = LyricsExternalScreens()
        guard !displays.isEmpty else { return }
        let internalScreen = LyricsBuiltInScreen()
        guard CGDisplayIsOnline(internalScreen) == 1 || restoreDisplaysHotKey != nil else { return }
        guard LyricsSetExternalScreensEnabled(displays, false) else {
            showMessage("未能关闭外接屏", "macOS 没有完成显示器切换。")
            return
        }
        disabledExternalScreens = displays
        updateScreenControls()
    }

    private let missionControlURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.exposelauncher")
    private let appGridURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.apps.launcher")
        ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.launchpad.launcher")

    @objc private func openMissionControl(_ sender: PlaybackButton) {
        openSystemApp(missionControlURL, from: sender)
    }

    @objc private func openAppGrid(_ sender: PlaybackButton) {
        openSystemApp(appGridURL, from: sender)
    }

    private func openSystemApp(_ url: URL?, from sender: PlaybackButton) {
        sender.acknowledgePress()
        guard !demo, let url else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    @objc private func lowerKeyboardBrightness(_ sender: PlaybackButton) {
        stepKeyboardBrightness(by: -1.0 / 16, from: sender)
    }

    @objc private func raiseKeyboardBrightness(_ sender: PlaybackButton) {
        stepKeyboardBrightness(by: 1.0 / 16, from: sender)
    }

    private func updateAutomaticKeyboardBacklightMenu() {
        let automatic = demo ? -1 : LyricsReadKeyboardBacklightAutomatic()
        automaticKeyboardBacklightItem?.isHidden = automatic < 0
        automaticKeyboardBacklightItem?.state = automatic == 1 ? .on : .off
    }

    @objc private func toggleAutomaticKeyboardBacklight() {
        guard !demo else { return }
        let previous = LyricsReadKeyboardBacklightAutomatic()
        guard previous >= 0 else { return }
        let enable = previous == 0
        let changed = LyricsSetKeyboardBacklightAutomatic(enable)
        updateAutomaticKeyboardBacklightMenu()
        let level = LyricsReadKeyboardBrightness()
        if level >= 0 {
            let message = changed ? (enable ? "已开启自动调节" : "已切换手动调节") : "无法切换调节方式"
            controlIndicator.show(.keyboard, level: CGFloat(level), status: message)
        }
    }

    private func stepKeyboardBrightness(by delta: Float, from sender: PlaybackButton) {
        sender.acknowledgePress()
        guard !demo else { return }
        let level = LyricsReadKeyboardBrightness()
        guard level >= 0 else { return }
        let requested = min(1, max(0, level + delta))
        let accepted = LyricsSetKeyboardBrightness(requested)
        let applied = LyricsReadKeyboardBrightness()
        guard applied >= 0 else { return }
        let status: String?
        if delta > 0, applied == 0, LyricsKeyboardBacklightIsSuppressed(),
           LyricsReadKeyboardBacklightAutomatic() == 1 {
            status = "自动调节中，可在 F 菜单关闭"
        } else if !accepted || (requested != level && abs(applied - level) < 0.0001) {
            status = "调节未生效"
        } else {
            status = nil
        }
        controlIndicator.show(.keyboard, level: CGFloat(applied), status: status)
    }

    @objc private func lowerBrightness(_ sender: PlaybackButton) {
        stepBrightness(by: -1.0 / 16, from: sender)
    }

    @objc private func raiseBrightness(_ sender: PlaybackButton) {
        stepBrightness(by: 1.0 / 16, from: sender)
    }
    @objc private func lowerVolume(_ sender: PlaybackButton) {
        stepVolume(increase: false, from: sender)
    }

    @objc private func raiseVolume(_ sender: PlaybackButton) {
        stepVolume(increase: true, from: sender)
    }

    private func stepBrightness(by delta: Float, from sender: PlaybackButton) {
        sender.acknowledgePress()
        guard !demo else { return }
        let level = LyricsReadBrightness()
        guard level >= 0, LyricsSetBrightness(min(1, max(0, level + delta))) else { return }
        let applied = LyricsReadBrightness()
        if applied >= 0 { controlIndicator.show(.screen, level: CGFloat(applied)) }
    }

    private func stepVolume(increase: Bool, from sender: PlaybackButton) {
        sender.acknowledgePress()
        let delta: Float = increase ? 1.0 / 16 : -1.0 / 16
        if demo {
            demoVolume = min(1, max(0, demoVolume + delta))
            refreshVolumeControls()
            return
        }
        var muted = ObjCBool(false)
        _ = LyricsReadMute(&muted)
        // macOS media keys unmute the output. Write the level directly while muted.
        if !muted.boolValue, LyricsPostVolumeKey(increase) { return }
        let level = LyricsReadVolume()
        guard level >= 0 else { return }
        guard setControlVolume(min(1, max(0, level + delta))) else { return }
        showVolumeIndicator()
        refreshVolumeControls()
    }

    @objc private func openTimeline() {
        guard timeline == nil, preview || (player == .music && currentID != nil) else { return }
        let duration = preview ? 30 : music?.duration ?? 0
        guard duration > 0, duration <= 86_400 else { return }
        timeline = VerseTimeline(frame: CGRect(x: 0, y: 0, width: rowWidth - 43, height: 30),
                                 duration: duration, position: playbackPosition(at: ProcessInfo.processInfo.systemUptime),
                                 preview: { [weak self] position in
            guard let self else { return "" }
            let time = lyricPosition(position, offsetTenths: self.offsetTenths)
            return self.activeLyrics.last(where: { $0.time <= time })?.text ?? ""
        }, commit: { [weak self] in self?.seek(to: $0) })
        display.update("", moving: false)
        updateControls()
    }

    @objc private func closeTimeline() {
        timeline = nil
        updateControls()
        renderLyrics(at: ProcessInfo.processInfo.systemUptime)
    }

    private func seek(to position: Double) {
        let session = timeline
        if preview {
            playbackClock.reset(to: position, at: ProcessInfo.processInfo.systemUptime, running: playing)
            finishSeek(session)
            return
        }
        guard let music, currentID == "music:\(music.id)" else { closeTimeline(); return }
        // Leave a small margin at the end so release doesn't advance to a different track.
        let target = min(position, max(0, music.duration - 0.25))
        playerCommands.async { [weak self] in
            guard let self else { return }
            let sent = LyricsSeekMusic(target, music.id)
            // Streaming audio may report the old position until Music finishes seeking.
            self.playerCommands.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                let verified = sent ? LyricsReadMusicState(music.id).flatMap(MusicSnapshot.init) : nil
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentID == "music:\(music.id)" else { return }
                    if let verified, verified.id == music.id, abs(verified.position - target) <= 2 {
                        self.music = verified
                        self.updatePlayback(at: ProcessInfo.processInfo.systemUptime, immediately: true)
                    } else if self.timeline === session {
                        self.showMessage("Apple Music 未确认跳转", "请在「音乐」App 里确认当前播放位置。")
                    }
                    if self.timeline === session { self.closeTimeline() }
                    self.refreshMusic()
                }
            }
        }
    }

    private func finishSeek(_ session: VerseTimeline?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let session, self.timeline === session else { return }
            self.closeTimeline()
        }
    }

    private func makeStripButton(_ button: NSButton, symbol: String, flip: Bool = false) {
        if let path = Bundle.main.url(forResource: symbol, withExtension: "png", subdirectory: "NativeSymbols"),
           let image = NSImage(contentsOf: path) {
            let size = button.frame.size
            button.image = NSImage(size: size, flipped: false) { rect in
                NSGraphicsContext.saveGraphicsState()
                if flip {
                    let transform = NSAffineTransform()
                    transform.translateX(by: size.width, yBy: 0)
                    transform.scaleX(by: -1, yBy: 1)
                    transform.concat()
                }
                image.draw(in: rect)
                NSGraphicsContext.restoreGraphicsState()
                return true
            }
        }
        (button.cell as? NSButtonCell)?.highlightsBy = []
        button.layer?.backgroundColor = NSColor.clear.cgColor
    }

    @objc private func toggleMusicOptions(_ sender: NSButton) {
        afterControlFlash(sender) { [self] in
            showsMusicOptions.toggle()
            if showsMusicOptions {
                refreshFavorite()
                refreshPlayMode()
            }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                updateMusicOptions()
                switchingControls = false
                return
            }

            musicOptions?.isHidden = false
            musicOptionsArrow?.isHidden = true
            animateControls(duration: 0.18) {
                layoutMusicOptions(animated: true)
            } completion: { [weak self, weak strip = playbackStrip] in
                guard let self else { return }
                if let strip, self.playbackStrip === strip { self.updateMusicOptions() }
                self.switchingControls = false
            }
        }
    }

    private func refreshFavorite() {
        guard !demo else { return }
        if player == .music {
            refreshMusic()
        } else {
            refreshPlayerMenu()
        }
    }

    private func updateMusicOptions() {
        musicOptions?.isHidden = !showsMusicOptions
        musicOptionsArrow?.isHidden = showsMusicOptions
        layoutMusicOptions(animated: false)
    }

    private func layoutMusicOptions(animated: Bool) {
        let visibleStripWidth = showsMusicOptions ? (musicOptions?.frame.maxX ?? stripWidth) : stripWidth
        let strip = animated ? playbackStrip?.animator() : playbackStrip
        strip?.setFrameSize(NSSize(width: visibleStripWidth, height: 30))
        let lyricCenter = rowWidth / 2 + CGFloat(lyricCenterOffset)
        let margin = stripWidth + 14
        let leftEdge = visibleStripWidth + 14
        let lyricWidth = 2 * min(lyricCenter - leftEdge, rowWidth - margin - lyricCenter)
        let lyricView = animated ? display.animator() : display
        lyricView.frame = CGRect(x: lyricCenter - lyricWidth / 2, y: 0, width: lyricWidth, height: 30)
        display.needsDisplay = true
    }

    private func controlStrip(at origin: CGFloat, separators: [CGFloat], in row: NSView) -> NSView {
        let strip = NSView(frame: CGRect(x: origin, y: 0, width: stripWidth, height: 30))
        strip.wantsLayer = true
        strip.layer?.backgroundColor = NSColor(white: 0.21, alpha: 1).cgColor
        strip.layer?.cornerRadius = 6
        strip.layer?.masksToBounds = true
        row.addSubview(strip)
        for x in separators {
            let separator = CALayer()
            separator.frame = CGRect(x: x, y: 0, width: 2, height: 30)
            separator.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
            strip.layer?.addSublayer(separator)
        }
        return strip
    }

    @objc private func showBrightness() {
        adjustment = .brightness
        updateControls()
    }

    @objc private func showVolume() {
        adjustment = .volume
        updateControls()
    }

    @objc private func closeAdjustment() {
        adjustment = nil
        updateControls()
        tick()
    }

    private func renderAdjustment(_ kind: Adjustment, in row: NSView) {
        let close = button("xmark", label: "收起调节",
                           frame: CGRect(x: rowWidth - 71, y: 0, width: 71, height: 30),
                           action: #selector(closeAdjustment))
        let value = kind == .brightness ? LyricsReadBrightness() : LyricsReadVolume()
        let slider = NSSlider(value: Double(max(value, 0)), minValue: 0, maxValue: 1,
                              target: self, action: #selector(adjustSlider(_:)))
        slider.setAccessibilityLabel(kind == .brightness ? "内建屏亮度" : "系统音量")
        slider.isContinuous = true
        slider.isEnabled = value >= 0 || demo
        slider.frame = CGRect(x: rowWidth / 2 - 227, y: 3, width: 454, height: 24)
        row.addSubview(slider)
        row.addSubview(close)
    }

    @objc private func adjustSlider(_ slider: NSSlider) {
        guard !demo, let adjustment else { return }
        let rawValue = slider.floatValue
        // The visual ends sit a few points inside AppKit's slider hit area.
        let value: Float
        switch rawValue {
        case ...0.03: value = 0
        case 0.97...: value = 1
        default: value = rawValue
        }
        let applied = adjustment == .brightness ? LyricsSetBrightness(value) : setControlVolume(value)
        if applied {
            if value != rawValue { slider.floatValue = value }
            if adjustment == .volume { showVolumeIndicator() }
        } else {
            updateControls()
        }
    }

    private func showVolumeIndicator() {
        let level = LyricsReadVolume()
        guard level >= 0 else { return }
        var muted = ObjCBool(false)
        _ = LyricsReadMute(&muted)
        controlIndicator.show(.volume(muted: muted.boolValue), level: CGFloat(level))
    }

    private func setControlVolume(_ volume: Float) -> Bool {
        guard LyricsSetVolume(volume) else { return false }
        if volume == 0 { _ = LyricsSetMute(true) }
        return true
    }

    private func refreshVolumeControls() {
        guard let muteButton else { return }
        let volume = demo ? demoVolume : LyricsReadVolume()
        var muted = ObjCBool(muteButton.showsMuted == true)
        muteButton.isEnabled = demo || LyricsReadMute(&muted)
        if muteButton.isEnabled {
            if !demo, !muted.boolValue, volume >= 0 { lastAudibleVolume = volume }
            let displayedVolume = muted.boolValue && !demo && volume <= 0 ? lastAudibleVolume ?? volume : volume
            muteButton.showMuteState(muted.boolValue, volume: max(0, displayedVolume))
        }
        lowerVolumeButton?.isEnabled = volume >= 0
        raiseVolumeButton?.isEnabled = volume >= 0
        lowerVolumeButton?.showVolumeStep(increase: false, volume: volume)
        raiseVolumeButton?.showVolumeStep(increase: true, volume: volume)
    }

    @objc private func toggleMute(_ sender: PlaybackButton) {
        sender.acknowledgePress()
        if demo {
            sender.showMuteState(sender.showsMuted != true, volume: demoVolume)
        } else {
            var muted = ObjCBool(false)
            if LyricsReadMute(&muted) {
                let volume = LyricsReadVolume()
                if !muted.boolValue, volume >= 0 { lastAudibleVolume = volume }
                if muted.boolValue, volume == 0, let lastAudibleVolume, lastAudibleVolume > 0 {
                    guard LyricsSetVolume(lastAudibleVolume) else { return }
                }
                _ = LyricsSetMute(!muted.boolValue)
            }
            refreshVolumeControls()
        }
    }

    @objc private func previousTrack(_ sender: PlaybackButton) { sendPlayerCommand(.previous, from: sender) }
    @objc private func togglePlayback(_ sender: PlaybackButton) { sendPlayerCommand(.togglePlayback, from: sender) }
    @objc private func nextTrack(_ sender: PlaybackButton) { sendPlayerCommand(.next, from: sender) }
    @objc private func likeTrack(_ sender: PlaybackButton) {
        guard !demo, player == .music else {
            sendPlayerCommand(.like, from: sender)
            return
        }
        guard let music, currentID == "music:\(music.id)", music.liked != nil else { return }
        sender.acknowledgePress()
        let desired = !(requestedFavorite ?? liked)
        favoriteRequest += 1
        let request = favoriteRequest
        requestedFavorite = desired
        favoriteConfirmationDeadline = nil
        updatePlayerGlyphs()
        playerCommands.async { [weak self] in
            let success = LyricsSetMusicFavorite(desired, music.id)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.favoriteRequest == request {
                    if success {
                        self.favoriteConfirmationDeadline = ProcessInfo.processInfo.systemUptime + 2.5
                    } else {
                        self.requestedFavorite = nil
                        self.updatePlayerGlyphs()
                    }
                }
                self.refreshMusic()
            }
        }
    }

    @objc private func cyclePlayMode(_ sender: PlaybackButton) {
        sender.acknowledgePress()
        guard let mode = (requestedPlayMode ?? selectedPlayMode)?.next, let command = mode.command else { return }
        if demo {
            selectedPlayMode = mode
            updatePlayerGlyphs()
            return
        }
        playModeRequest += 1
        let request = playModeRequest
        requestedPlayMode = mode
        playModeConfirmationDeadline = nil
        updatePlayerGlyphs()
        performPlayerCommand(command) { [weak self] success in
            guard let self, self.playModeRequest == request else { return }
            if success {
                self.playModeConfirmationDeadline = ProcessInfo.processInfo.systemUptime + 1.5
            } else {
                self.requestedPlayMode = nil
                self.updatePlayerGlyphs()
            }
            self.refreshPlayMode()
        }
    }

    @objc private func refreshStatus(_ sender: NSMenuItem) {
        guard !demo else { return }
        let source = targetPlayer
        if lyricsFailure != nil || (lyricsAttempted && activeLyrics.isEmpty && request == nil) {
            lyricsAttempted = false
            lyricsFailure = nil
        }
        if source == .music {
            sender.title = "正在刷新 Apple Music…"
            sender.isEnabled = false
            refreshMusic(manual: sender)
            return
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.netease.163music").isEmpty else {
            finishStatusRefresh(sender, source: .netEase, mode: nil)
            return
        }
        sender.title = "正在刷新网易云…"
        sender.isEnabled = false
        lastStateRead = -.infinity
        updatePlayback(at: ProcessInfo.processInfo.systemUptime)
        refreshPlayerMenu()
        refreshPlayMode(manual: sender)
    }

    private func finishStatusRefresh(_ item: NSMenuItem, source: Player, mode: PlayMode?) {
        let feedback = "刷新状态（\(source.rawValue) · \(mode.map { "已读回\($0.title)" } ?? "未读到模式")）"
        item.title = feedback
        item.isEnabled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak item] in
            if item?.title == feedback { item?.title = "刷新状态（\(source.rawValue)）" }
        }
    }

    private var visiblePlayMode: PlayMode? { requestedPlayMode ?? selectedPlayMode }

    private func refreshPlayMode(manual: NSMenuItem? = nil) {
        let force = manual != nil
        guard !demo, player == .netEase,
              force || (!readingPlayMode && ((showsMusicOptions && modeButton != nil) || requestedPlayMode != nil)) else {
            if let manual { finishStatusRefresh(manual, source: .netEase, mode: nil) }
            return
        }
        if !force { readingPlayMode = true }
        lastModeRead = ProcessInfo.processInfo.systemUptime
        let request = playModeRequest
        modeReads.async { [weak self] in
            guard let self else { return }
            let mode = self.modeReader.read(force: force).flatMap { PlayMode(rawValue: $0.0.playingMode) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let manual {
                    self.finishStatusRefresh(manual, source: .netEase, mode: mode)
                } else {
                    self.readingPlayMode = false
                }
                guard self.player == .netEase else { return }
                let previouslyShown = self.visiblePlayMode
                if let mode { self.selectedPlayMode = mode }
                let confirmedOrExpired = self.playModeConfirmationDeadline.map {
                    self.selectedPlayMode == self.requestedPlayMode || ProcessInfo.processInfo.systemUptime >= $0
                } ?? false
                let manualCorrection = force && mode != nil && self.playModeConfirmationDeadline != nil
                if request == self.playModeRequest && (manualCorrection || confirmedOrExpired) {
                    self.requestedPlayMode = nil
                    self.playModeConfirmationDeadline = nil
                }
                if previouslyShown != self.visiblePlayMode {
                    self.updatePlayerGlyphs()
                    if previouslyShown != nil && self.requestedPlayMode == nil && !force {
                        self.modeButton?.acknowledgeStateChange()
                    }
                }
            }
        }
    }

    private func refreshPlaybackGlyph(at now: Double) {
        let running = menuPlaying ?? playing
        let flash = playbackButtonState.observe(running: running, at: now)
        playButton?.showPlaybackControl(pauses: playbackButtonState.showsPause ?? running)
        if flash { playButton?.acknowledgeStateChange() }
    }

    private func updatePlayerGlyphs() {
        refreshPlaybackGlyph(at: ProcessInfo.processInfo.systemUptime)
        let favorite = player == .music || demo ? requestedFavorite ?? liked : netEaseFavorite
        if favorite == true {
            let label = player == .music ? "取消喜爱" : "取消喜欢"
            likeButton?.setGlyph("heart.fill", label: label, color: NSColor(srgbRed: 0.99, green: 0.23, blue: 0.31, alpha: 1))
        } else {
            let label = player == .music ? "标记为喜爱" : (favorite == nil ? "等待同步喜欢状态" : "喜欢歌曲")
            likeButton?.setGlyph("heart", label: label, color: favorite == nil ? .lightGray : .white)
        }
        let visibleMode = visiblePlayMode
        modeButton?.setGlyph(visibleMode?.symbol ?? "ellipsis", label: visibleMode?.title ?? "正在读取播放模式")
    }

    private func refreshPlayerMenu() {
        guard !demo, player == .netEase, !readingPlayerMenu else { return }
        readingPlayerMenu = true
        lastMenuRead = ProcessInfo.processInfo.systemUptime
        let trackRevision = favoriteRequest
        playerCommands.async { [weak self] in
            let state = LyricsReadPlayerMenuState()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readingPlayerMenu = false
                guard self.player == .netEase else { return }
                let wasPlaying = self.menuPlaying
                let wasLiked = self.netEaseFavorite
                self.netEaseMenuPlaying = state.playing == .unknown ? nil : state.playing == .on
                self.menuPlaying = self.netEaseMenuPlaying
                if trackRevision == self.favoriteRequest, self.currentID != nil, state.liked != .unknown {
                    self.netEaseFavorite = state.liked == .on
                }
                let playbackChanged = self.netEaseMenuPlaying.map { $0 != self.playing } ?? false
                if playbackChanged, let playing = self.netEaseMenuPlaying {
                    let now = ProcessInfo.processInfo.systemUptime
                    // Look for a changed track before a brief stop becomes visible on the button.
                    self.lastPlaybackUpdate = -.infinity
                    self.lastStateRead = -.infinity
                    self.setPlaybackRunning(playing, at: now)
                    self.renderLyrics(at: now)
                } else if self.menuPlaying != wasPlaying || self.netEaseFavorite != wasLiked {
                    self.updatePlayerGlyphs()
                }
                if let wasLiked, self.netEaseFavorite != wasLiked { self.likeButton?.acknowledgeStateChange() }
                if trackRevision != self.favoriteRequest && self.currentID != nil { self.refreshPlayerMenu() }
            }
        }
    }

    private func sendPlayerCommand(_ command: LyricsPlayerCommand, from sender: PlaybackButton) {
        sender.acknowledgePress()
        let now = ProcessInfo.processInfo.systemUptime
        if command == .togglePlayback {
            playbackButtonState.pressPlayback(at: now)
        } else if !demo, command == .previous || command == .next {
            playbackButtonState.beginTrackChange(at: now, awaitingTrack: true)
        }
        if demo {
            if command == .togglePlayback {
                setPlaybackRunning(!playing, at: ProcessInfo.processInfo.systemUptime)
            }
            if command == .like { liked.toggle() }
            updatePlayerGlyphs()
            renderLyrics(at: ProcessInfo.processInfo.systemUptime)
            return
        }
        performPlayerCommand(command) { [weak self] applied in
            guard let self, applied, self.player == .netEase, command == .previous || command == .next else { return }
            self.lastNetEaseTrackCommand = ProcessInfo.processInfo.systemUptime
            self.lastStateRead = -.infinity
        }
    }

    private func performPlayerCommand(_ command: LyricsPlayerCommand, completion: ((Bool) -> Void)? = nil) {
        if preferredPlayer != nil && currentID == nil { completion?(false); return }
        if player == .music {
            playerCommands.async { [weak self] in
                let success = LyricsSendMusicCommand(command)
                DispatchQueue.main.async { [weak self] in
                    completion?(success)
                    self?.refreshMusic()
                }
            }
            return
        }
        guard AXIsProcessTrusted() else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            AXIsProcessTrustedWithOptions(options as CFDictionary)
            completion?(false)
            return
        }
        playerCommands.async { [weak self] in
            let success = LyricsSendPlayerCommand(command)
            if !success {
                NSLog("NetEase menu did not accept playback control %ld", command.rawValue)
            }
            DispatchQueue.main.async { [weak self] in
                completion?(success)
                self?.refreshPlayerMenu()
            }
        }
    }

    private func dismiss() {
        stopControlStripTimer()
        if let panel { LyricsHideBar(panel) }
        display.removeFromSuperview()
        display.update("", moving: false)
        playButton = nil
        muteButton = nil
        lowerVolumeButton = nil
        raiseVolumeButton = nil
        likeButton = nil
        modeButton = nil
        musicOptions = nil
        musicOptionsArrow = nil
        playbackStrip = nil
        adjustment = nil
        showsExpandedControls = false
        switchingControls = false
        timeline = nil
        calibrationMarker = nil
        controls = nil
        panel = nil
    }

    @objc func screenWoke() {
        if controlStripState != nil {
            showLyrics()
        } else if panel != nil && playing {
            dismiss()
            openPanel()
        }
    }

    private func advanceControlStrip() {
        let now = ProcessInfo.processInfo.systemUptime
        switch controlStripState {
        case .releasingLyrics(let deadline):
            if LyricsControlStripIsExpanded() {
                controlStripState = .expanded
            } else if LyricsExpandControlStrip() {
                controlStripState = .waitingForExpanded(now + 0.6)
            } else if now >= deadline {
                showLyrics()
                return
            }
        case .waitingForExpanded(let deadline):
            if LyricsControlStripIsExpanded() {
                controlStripState = .expanded
            } else if now >= deadline {
                showLyrics()
                return
            }
        case .expanded:
            if !LyricsControlStripIsExpanded() {
                showLyrics()
                return
            }
        case nil:
            stopControlStripTimer()
        }
    }

    private func refreshMusic(manual: NSMenuItem? = nil) {
        let force = manual != nil
        guard usesMusic, !readingMusic || force else {
            if let manual { finishStatusRefresh(manual, source: .music, mode: nil) }
            return
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty else {
            music = nil
            musicEmbeddedLyrics = ""
            if let manual { finishStatusRefresh(manual, source: .music, mode: nil) }
            return
        }
        let priorID = force ? nil : music?.id
        let request = playModeRequest
        let favoriteRevision = favoriteRequest
        lastMusicRead = ProcessInfo.processInfo.systemUptime
        if !force { readingMusic = true }
        playerCommands.async { [weak self] in
            let permission = LyricsMusicPermission(false)
            let snapshot = permission == noErr ? LyricsReadMusicState(priorID).flatMap(MusicSnapshot.init) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let manual {
                    self.finishStatusRefresh(manual, source: .music, mode: self.usesMusic ? snapshot?.mode : nil)
                } else {
                    self.readingMusic = false
                }
                guard self.usesMusic else { return }
                self.musicPermissionStatus = permission
                let previous = self.visiblePlayMode
                let previousFavorite = self.requestedFavorite ?? self.liked
                self.music = snapshot
                if let text = snapshot?.embeddedLyrics { self.musicEmbeddedLyrics = text }
                if force && self.player == .music && snapshot?.mode != nil && request == self.playModeRequest {
                    self.requestedPlayMode = nil
                    self.playModeConfirmationDeadline = nil
                }
                if force && self.player == .music && snapshot?.liked != nil && favoriteRevision == self.favoriteRequest &&
                    self.favoriteConfirmationDeadline != nil {
                    self.requestedFavorite = nil
                    self.favoriteConfirmationDeadline = nil
                }
                let now = ProcessInfo.processInfo.systemUptime
                self.updatePlayback(at: now)
                if force && (previous != self.visiblePlayMode || previousFavorite != (self.requestedFavorite ?? self.liked)) {
                    self.updatePlayerGlyphs()
                }
                self.renderLyrics(at: now)
            }
        }
    }

    private func selectTrack(_ id: String?, samePlayer: Bool) {
        guard currentID != id else { return }
        if samePlayer && currentID != nil {
            playbackButtonState.beginTrackChange(at: ProcessInfo.processInfo.systemUptime)
        }
        requestedFavorite = nil
        favoriteConfirmationDeadline = nil
        favoriteRequest += 1
        request?.cancel()
        request = nil
        lyricsRequestRevision += 1
        currentID = id
        netEaseFavorite = nil
        songLyrics = SongLyrics()
        lyricsFailure = nil
        offsetTenths = id.flatMap { UserDefaults.standard.dictionary(forKey: preferenceKey)?[$0] as? Int } ?? 0
        localLyrics = id.flatMap { try? readLocalLyrics(localLyricsURL(for: $0)).1 }
        lyricsAttempted = false
        if player == .netEase {
            updatePlayerGlyphs()
            if id != nil { refreshPlayerMenu() }
        }
        if timeline != nil { closeTimeline() }
    }

    private func playbackPosition(at now: Double) -> Double {
        playbackClock.position(at: now)
    }

    private func setPlaybackRunning(_ running: Bool, at now: Double) {
        guard running != playing else { return }
        playbackClock.setRunning(running, at: now)
        updatePlayerGlyphs()
    }

    private func updatePlayback(at now: Double, immediately: Bool = false) {
        lastPlaybackUpdate = now
        netEaseRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.netease.163music").isEmpty
        musicRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty
        if !netEaseRunning { netEaseMenuPlaying = nil }
        let active = netEaseRunning && (netEaseMenuPlaying ?? LyricsAudioIsPlaying())
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if preferredPlayer == .music && (music == nil || !musicRunning || !usesMusic) {
            let samePlayer = player == .music
            if !samePlayer { resetControlsForSourceChange() }
            player = .music
            menuPlaying = false
            liked = false
            selectTrack(nil, samePlayer: samePlayer && musicRunning && usesMusic)
            setPlaybackRunning(false, at: now)
            updatePlayerGlyphs()
            return
        }
        if let music, musicRunning, preferredPlayer == .music ||
            (preferredPlayer == nil &&
             ((music.playing && (!active || front == "com.apple.Music" || (player == .music && front != "com.netease.163music"))) ||
              (!active && (front == "com.apple.Music" || player == .music || !netEaseRunning)))) {
            let previousMode = visiblePlayMode
            let samePlayer = player == .music
            let trackID = "music:\(music.id)"
            let isSameSong = currentID == trackID
            let playbackChanged = playing != music.playing
            let previousFavorite = requestedFavorite ?? liked
            let newFavorite = music.liked ?? (isSameSong ? liked : false)
            let changed = !samePlayer || playbackChanged || liked != newFavorite || selectedPlayMode != music.mode || !isSameSong
            if !samePlayer {
                resetControlsForSourceChange()
            }
            player = .music
            playbackClock.synchronize(music.position, sampledAt: music.sampledAt, running: music.playing,
                                      at: now, immediately: immediately || !isSameSong)
            menuPlaying = music.playing
            liked = newFavorite
            if music.liked == requestedFavorite || (favoriteConfirmationDeadline ?? .infinity) <= now {
                requestedFavorite = nil
                favoriteConfirmationDeadline = nil
            }
            selectedPlayMode = music.mode
            if selectedPlayMode == requestedPlayMode || (playModeConfirmationDeadline ?? .infinity) <= now {
                requestedPlayMode = nil
                playModeConfirmationDeadline = nil
            }
            selectTrack(trackID, samePlayer: samePlayer)
            if !lyricsAttempted {
                lyricsAttempted = true
                songLyrics = SongLyrics(ordinary: parseLRC(musicEmbeddedLyrics), source: "本地歌词")
                if songLyrics.ordinary.isEmpty && usesOnlineLyrics { loadMusicLyrics(music) }
            }
            if changed || previousMode != visiblePlayMode || previousFavorite != (requestedFavorite ?? liked) {
                updatePlayerGlyphs()
            }
            if samePlayer && isSameSong {
                if previousFavorite != (requestedFavorite ?? liked) { likeButton?.acknowledgeStateChange() }
                if previousMode != nil && previousMode != visiblePlayMode { modeButton?.acknowledgeStateChange() }
            }
            return
        }
        var newNetEasePosition = false
        var netEaseSampleTime = now
        if netEaseRunning && now - lastStateRead >= netEaseReadInterval(at: now) {
            lastStateRead = now
            if let (state, record) = reader.read(), record != encryptedState {
                encryptedState = record
                netEaseTrack = state
                newNetEasePosition = true
                netEaseSampleTime = ProcessInfo.processInfo.systemUptime
            }
        }
        let playerChanged = player != .netEase
        if playerChanged {
            player = .netEase
            menuPlaying = netEaseMenuPlaying
            liked = false
            resetControlsForSourceChange()
            lastModeRead = -Double.infinity
            lastMenuRead = -Double.infinity
        }
        if netEaseRunning, let state = netEaseTrack {
            let switched = playerChanged || currentID != state.id
            selectTrack(state.id, samePlayer: !playerChanged)
            if switched || newNetEasePosition {
                playbackClock.synchronize(state.current, sampledAt: netEaseSampleTime, running: active,
                                          at: netEaseSampleTime, immediately: switched, fromCache: true)
            }
        } else {
            selectTrack(nil, samePlayer: false)
        }
        setPlaybackRunning(active, at: now)
        if playerChanged { updatePlayerGlyphs() }
        if !lyricsAttempted, let id = currentID { loadLyrics(id) }
    }

    private func resetControlsForSourceChange() {
        playbackButtonState = PlaybackButtonState()
        selectedPlayMode = nil
        playModeRequest += 1
        requestedPlayMode = nil
        playModeConfirmationDeadline = nil
    }

    private func syncPlayerControls() {
        let now = ProcessInfo.processInfo.systemUptime
        if usesMusic && now - lastMusicRead >= (player == .music ? 0.17 : 0.65) { refreshMusic() }
        guard player == .netEase else { return }
        let menuInterval = panel == nil ? 0.55 : 0.09
        if now - lastMenuRead >= menuInterval {
            refreshPlayerMenu()
        }
        if now - lastModeRead >= 0.09 {
            refreshPlayMode()
        }
    }

    private func netEaseReadInterval(at now: Double) -> Double {
        let trackingNetEase = player == .netEase && (panel != nil || now - lastNetEaseTrackCommand < 1.4)
        return trackingNetEase ? 0.2 : 0.8
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if !demo && now - lastPlaybackUpdate >= netEaseReadInterval(at: now) {
            refreshVolumeControls()
            updatePlayback(at: now)
        }
        refreshPlaybackGlyph(at: now)
        renderLyrics(at: now)
    }

    private func renderLyrics(at now: Double) {
        if netEaseIsFrontmost && calibrationOffset == nil && panel != nil { dismiss() }
        var playback = playbackPosition(at: now)
        if preview && playback >= 30 {
            playback = 30
            if playing {
                playbackClock.reset(to: playback, at: now, running: false)
                updatePlayerGlyphs()
            }
        }
        if let timeline { timeline.follow(playback); return }
        let position = lyricPosition(playback, offsetTenths: offsetTenths)
        let lyrics = activeLyrics
        let index = lyrics.lastIndex(where: { $0.time <= position })
        let line = index.map { lyrics[$0] }
        let nextTime = index.flatMap { $0 + 1 < lyrics.count ? lyrics[$0 + 1].time : nil }
        let karaoke = usesKaraoke
        let cue = karaoke && showsCue ? EntryCue(at: position, after: line, next: lyrics[(index.map { $0 + 1 } ?? 0)...]
            .first(where: { !$0.text.isEmpty })?.time) : nil
        let text: String
        if let line { text = line.text.isEmpty ? "♪" : line.text }
        else if request != nil && lyrics.isEmpty { text = "" }
        else if currentID == nil { text = preferredPlayer == nil ? "音乐未在播放" : "\(targetPlayer.rawValue) 等待播放" }
        else { text = "♪" }
        if !preview && (!lyrics.isEmpty || (currentID != nil && playing)) && panel == nil && controlStripState == nil &&
            !hidden && touchBarAvailable && !netEaseIsFrontmost {
            openPanel()
        }
        if controlStripState == nil && (preview || panel != nil) && adjustment == nil && calibrationOffset == nil &&
            !showsExpandedControls {
            let visibleLine = line.flatMap { $0.text.isEmpty ? nil : $0 }
            display.update(text, lyric: visibleLine, nextLine: nextTime, karaoke: karaoke,
                           clock: playbackClock, offsetTenths: offsetTenths,
                           moving: playing && (visibleLine != nil || cue != nil), cue: cue)
        }
    }

    private func loadLyrics(_ id: String) {
        lyricsAttempted = true
        request?.cancel()
        if let saved = cache[id] {
            songLyrics = saved
            return
        }
        guard let url = URL(string: "https://music.163.com/api/song/lyric/v1?id=\(id)&lv=1&kv=1&tv=1&rv=1&yv=1&ytv=1&yrv=1") else { return }
        var query = URLRequest(url: url, timeoutInterval: 8)
        query.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        fetchLyrics(query, id: id) { json in
            let precise = (json["yrc"] as? [String: Any]).flatMap { $0["lyric"] as? String }.map(parseYRC) ?? []
            let ordinary = (json["lrc"] as? [String: Any]).flatMap { $0["lyric"] as? String }.map(parseLRC) ?? []
            return SongLyrics(ordinary: ordinary, wordTimed: precise, source: "同步歌词")
        }
    }

    private func loadMusicLyrics(_ music: MusicSnapshot) {
        let id = "music:\(music.id)"
        if let saved = cache[id] {
            songLyrics = saved
            return
        }
        guard !music.artist.isEmpty, (1...3600).contains(music.duration),
              var components = URLComponents(string: "https://lrclib.net/api/get") else { return }
        components.queryItems = [
            URLQueryItem(name: "track_name", value: music.title),
            URLQueryItem(name: "artist_name", value: music.artist),
            URLQueryItem(name: "album_name", value: music.album),
            URLQueryItem(name: "duration", value: String(Int(music.duration.rounded()))),
        ]
        guard let url = components.url else { return }
        var query = URLRequest(url: url, timeoutInterval: 8)
        query.setValue("FreeKey Verse/0.4.0 (macOS lyrics utility)", forHTTPHeaderField: "User-Agent")
        fetchLyrics(query, id: id) { json in
            SongLyrics(ordinary: (json["syncedLyrics"] as? String).map(parseLRC) ?? [], source: "LRCLIB 同步歌词")
        }
    }

    private func fetchLyrics(_ query: URLRequest, id: String, parse: @escaping ([String: Any]) -> SongLyrics) {
        lyricsRequestRevision += 1
        let revision = lyricsRequestRevision
        lyricsFailure = nil
        let session = URLSession(configuration: .ephemeral)
        request = session.dataTask(with: query) { [weak self] data, response, error in
            defer { session.finishTasksAndInvalidate() }
            let status = (response as? HTTPURLResponse)?.statusCode
            let parsed: SongLyrics?
            if let data, data.count <= 1_048_576, status == 200,
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                parsed = parse(json)
            } else {
                parsed = nil
            }
            let failure = error != nil ? "歌词服务连接失败 · 可点刷新状态"
                : status == 404 ? "已连接 · 未匹配到同步歌词"
                : "歌词服务返回异常 · 可点刷新状态"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.currentID == id, self.lyricsRequestRevision == revision else { return }
                self.request = nil
                if let parsed, parsed.lines(karaoke: true).contains(where: { !$0.text.isEmpty }) {
                    if self.cache.count >= 32 { self.cache.removeAll() }
                    self.cache[id] = parsed
                    self.songLyrics = parsed
                } else {
                    self.lyricsFailure = parsed == nil ? failure : "已连接 · 未匹配到同步歌词"
                }
                self.renderLyrics(at: ProcessInfo.processInfo.systemUptime)
            }
        }
        request?.resume()
    }
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--render-icon" {
    try renderVerseIcon(to: URL(fileURLWithPath: CommandLine.arguments[2]))
} else if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--login-item" {
    let service = SMAppService.mainApp
    switch CommandLine.arguments[2] {
    case "enable": if service.status != .enabled { try service.register() }
    case "disable": if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
    default: exit(2)
    }
    print("Login item status: \(service.status.rawValue)")
} else if CommandLine.arguments.contains("--check-status") {
    print("Login item: \(SMAppService.mainApp.status == .enabled ? "enabled" : "disabled")")
    print("Karaoke mode: \(UserDefaults.standard.bool(forKey: "KaraokeMode"))")
    print("Apple Music enabled: \(UserDefaults.standard.bool(forKey: "AppleMusicEnabled"))")
} else if CommandLine.arguments.contains("--check") {
    precondition([Float(0), 0.1, 0.5, 0.9, 1].map(speakerWaves(for:)) == [0, 1, 2, 3, 3])
    let fixture = parseLRC("[offset:100]\n[00:02.00][00:03.25]测试\n[00:09.00]")
    precondition(fixture.count == 3 && abs(fixture[1].time - 3.15) < 0.001 && fixture[2].text.isEmpty)
    let timed = parseYRC("[1000,2100](1000,1000,0)晚风(2200,900,0)吹过")
    precondition(timed.count == 1 && timed[0].text == "晚风吹过")
    precondition(abs(timed[0].end(before: nil) - 3.1) < 0.001)
    precondition(timed[0].words.map(\.textEnd) == [2, 4])
    let wordSweep = WordHighlight(words: timed[0].words, lineStart: timed[0].time) { $0 == 2 ? 40 : 60 }!
    precondition(wordSweep.width(at: 0.9) == 0 && wordSweep.width(at: 1.5) == 20)
    precondition(wordSweep.width(at: 2.0) == 40 && wordSweep.width(at: 2.1) == 40 && wordSweep.width(at: 2.2) == 40)
    precondition(abs(wordSweep.width(at: 2.65) - 50) < 0.001 && wordSweep.width(at: 3.1) == 60)
    let overlapping = parseYRC("[0,3000](0,2500,0)a(2000,1000,0)👋(2000,500,0)b")[0]
    precondition(overlapping.words.map(\.textEnd) == [1, 3, 4])
    let overlapSweep = WordHighlight(words: overlapping.words, lineStart: overlapping.time) { CGFloat($0 * 10) }!
    precondition(overlapSweep.width(at: 1) == 5 && overlapSweep.width(at: 2) == 10)
    precondition(overlapSweep.width(at: 2.5) == 25 && overlapSweep.width(at: 3) == 40)
    precondition(abs(fixture[0].lineHighlight(at: 2.525, until: fixture[1].time) - 0.5) < 0.001)
    precondition(fixture[0].end(before: 12) == fixture[0].time + 4)
    precondition(abs(lyricPosition(1, offsetTenths: 1) - 1.1) < 0.001)
    precondition(abs(lyricPosition(1, offsetTenths: -1) - 0.9) < 0.001)
    let cue = EntryCue(at: 0, after: nil, next: 5)!
    precondition((0..<5).map { cue.dots(at: Double($0)) } == [1, 2, 3, 4, 5])
    precondition(cue.dots(at: 3.999) == 4 && cue.dots(at: 4) == 5)
    precondition(cue.opacity(at: 4.5) == 1)
    precondition(abs(cue.opacity(at: 4.7) - 0.5) < 0.001)
    precondition(cue.opacity(at: 4.85) == 0)
    precondition(EntryCue(at: 5, after: nil, next: 5) == nil)
    precondition(EntryCue(at: 4, after: fixture[1], next: 5) == nil)
    precondition(EntryCue(at: 7, after: timed[0], next: 12) != nil)
    var button = PlaybackButtonState()
    precondition(!button.observe(running: true, at: 0) && button.showsPause == true)
    button.beginTrackChange(at: 1, awaitingTrack: true)
    precondition(!button.observe(running: false, at: 1.3) && button.showsPause == true)
    button.beginTrackChange(at: 1.4)
    precondition(!button.observe(running: true, at: 1.5) && button.showsPause == true)
    precondition(!button.observe(running: true, at: 2.3) && button.showsPause == true)
    button.beginTrackChange(at: 3)
    precondition(!button.observe(running: false, at: 3.3) && button.showsPause == true)
    precondition(!button.observe(running: false, at: 3.9) && button.showsPause == false)
    precondition(!button.observe(running: true, at: 4) && button.showsPause == false)
    precondition(button.observe(running: true, at: 4.31) && button.showsPause == true)
    precondition(!button.observe(running: false, at: 5) && button.showsPause == true)
    precondition(!button.observe(running: true, at: 5.1) && button.showsPause == true)
    precondition(!button.observe(running: false, at: 6) && button.showsPause == true)
    precondition(!button.observe(running: false, at: 6.4) && button.showsPause == true)
    precondition(button.observe(running: false, at: 6.66) && button.showsPause == false)
    precondition(!button.observe(running: true, at: 6.7) && button.showsPause == false)
    button.beginTrackChange(at: 6.8)
    precondition(!button.observe(running: true, at: 7.1) && button.showsPause == false)
    button.beginTrackChange(at: 7.2, awaitingTrack: true)
    button.pressPlayback(at: 7.3)
    precondition(!button.observe(running: true, at: 7.35) && button.showsPause == true)
    button.pressPlayback(at: 7.5)
    precondition(!button.observe(running: false, at: 7.6) && button.showsPause == false)

    var clock = PlaybackClock()
    clock.reset(to: 10, at: 0, running: true)
    clock.synchronize(10.8, sampledAt: 1, running: true, at: 1)
    precondition(clock.position(at: 1) == 11)
    precondition(abs(clock.position(at: 2) - 11.95) < 0.001)
    clock.synchronize(12.2, sampledAt: 2, running: true, at: 2)
    precondition(abs(clock.position(at: 2) - 11.95) < 0.001)
    precondition(abs(clock.position(at: 3) - 13.0125) < 0.001)
    clock.synchronize(4, sampledAt: 3, running: true, at: 3)
    clock.synchronize(4, sampledAt: 3, running: true, at: 3.1)
    precondition(clock.position(at: 3.1) > 13)
    clock.synchronize(13.4, sampledAt: 3.4, running: true, at: 3.4)
    clock.synchronize(25, sampledAt: 4, running: true, at: 4)
    precondition(clock.position(at: 4) < 15)
    clock.synchronize(25.2, sampledAt: 4.2, running: true, at: 4.2)
    precondition(clock.position(at: 4.2) == 25.2)
    clock.synchronize(25.16, sampledAt: 4.3, running: false, at: 4.3)
    let paused = clock.position(at: 4.3)
    clock.synchronize(25.18, sampledAt: 4.4, running: false, at: 4.4)
    precondition(clock.position(at: 5.3) == paused)
    clock.synchronize(2, sampledAt: 5, running: false, at: 5, immediately: true)
    precondition(clock.position(at: 5) == 2)
    clock.setRunning(true, at: 6)
    precondition(clock.position(at: 7) == 3)
    var cacheClock = PlaybackClock()
    cacheClock.synchronize(40, sampledAt: 0, running: true, at: 0, immediately: true, fromCache: true)
    cacheClock.synchronize(41, sampledAt: 1.2, running: true, at: 1.2, fromCache: true)
    precondition(abs(cacheClock.position(at: 1.2) - 41.2) < 0.001)
    cacheClock.synchronize(105, sampledAt: 2, running: true, at: 2, fromCache: true)
    precondition(cacheClock.position(at: 2) == 105)
    cacheClock.synchronize(42, sampledAt: 2.3, running: true, at: 2.3, fromCache: true)
    precondition(cacheClock.position(at: 2.3) > 105)
    cacheClock.synchronize(106, sampledAt: 2.8, running: true, at: 2.8, fromCache: true)
    cacheClock.synchronize(18, sampledAt: 3.4, running: true, at: 3.4, fromCache: true)
    precondition(cacheClock.position(at: 3.4) == 18)
    cacheClock.setRunning(false, at: 4)
    cacheClock.synchronize(65, sampledAt: 4.7, running: false, at: 4.7, fromCache: true)
    precondition(cacheClock.position(at: 5) == 65)
    var pausedMusic = PlaybackClock()
    pausedMusic.synchronize(20, sampledAt: 0, running: false, at: 0, immediately: true)
    pausedMusic.synchronize(21.1, sampledAt: 1, running: false, at: 1)
    pausedMusic.synchronize(21.1, sampledAt: 1.2, running: false, at: 1.2)
    precondition(pausedMusic.position(at: 1.2) == 21.1)
    precondition(karaokeShift(litWidth: 300, visibleWidth: 400, overflow: 100) == 0)
    precondition(karaokeShift(litWidth: 390, visibleWidth: 400, overflow: 100) == 42)
    let player = NetEaseState<Playback>(marker: "lastPlaying", maxEncodedLength: 1_024) { $0.id != nil }.read()
    print("Lyrics, entry cue and playback clock checks passed. NetEase cached state readable: \(player != nil). NetEase audio active: \(LyricsAudioIsPlaying()).")
} else if CommandLine.arguments.contains("--check-controls") {
    let brightness = LyricsReadBrightness()
    let volume = LyricsReadVolume()
    var mute = ObjCBool(false)
    let readableMute = LyricsReadMute(&mute)
    let brightnessOK = brightness >= 0 && LyricsSetBrightness(brightness)
    let volumeOK = volume >= 0 && LyricsSetVolume(volume)
    let muteOK = readableMute && LyricsSetMute(mute.boolValue)
    print("Brightness read/write: \(brightnessOK); volume read/write: \(volumeOK); mute read/write: \(muteOK)")
} else {
    let app = NSApplication.shared
    let delegate = LyricsApp()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
