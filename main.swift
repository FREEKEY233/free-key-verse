import AppKit
import ApplicationServices
import Darwin
import QuartzCore
import CoreText
import ServiceManagement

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

struct LyricWord {
    let time: Double
    let end: Double
    let endIndex: Int
}

struct Lyric {
    let time: Double
    let text: String
    var words: [LyricWord] = []

    func highlight(at position: Double, until nextLine: Double?) -> (index: Int, fraction: Double) {
        var previous = 0
        for word in words {
            if position < word.end {
                let fraction = min(1, max(0, (position - word.time) / (word.end - word.time)))
                return (previous, Double(word.endIndex - previous) * fraction)
            }
            previous = word.endIndex
        }
        if !words.isEmpty { return (previous, 0) }
        let end = nextLine ?? time + 4
        return (0, Double(text.utf16.count) * min(1, max(0, (position - time) / max(0.1, end - time))))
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
        var length = 0
        var words: [LyricWord] = []
        for (index, field) in tags.enumerated() {
            let start = NSMaxRange(field.range)
            let end = index + 1 < tags.count ? tags[index + 1].range.location : line.length
            guard end > start, let onset = Double(line.substring(with: field.range(at: 1))),
                  let duration = Double(line.substring(with: field.range(at: 2))) else { continue }
            text += line.substring(with: NSRange(location: start, length: end - start))
            length += end - start
            words.append(LyricWord(time: onset / 1000, end: (onset + max(1, duration)) / 1000, endIndex: length))
        }
        return words.isEmpty ? nil : Lyric(time: time / 1000, text: text, words: words)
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

private func resolvedSymbol(_ symbol: String, color: NSColor, pointSize: CGFloat) -> NSImage? {
    guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold)) else { return nil }
    return NSImage(size: image.size, flipped: false) { rect in
        image.draw(in: rect)
        color.setFill()
        rect.fill(using: .sourceIn)
        return true
    }
}

private final class PlaybackButton: NSButton {
    private let glyph = NSImageView()
    private var lastTouch = -Double.infinity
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
        setAccessibilityLabel(label)
        if glyph.superview == nil {
            glyph.frame = bounds
            glyph.imageScaling = .scaleNone
            glyph.wantsLayer = true
            glyph.setAccessibilityElement(false)
            addSubview(glyph)
        }
        // Match the apparent height of the native controls around these glyphs.
        let pointSize: CGFloat = switch symbol {
        case "play.fill": 19
        case "heart", "heart.fill": 16.5
        case "repeat", "repeat.1", "shuffle": 16.5
        default: 18
        }
        glyph.image = resolvedSymbol(symbol, color: color, pointSize: pointSize)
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

private final class LyricLine: NSView {
    private var bright = NSAttributedString()
    private var dim = NSAttributedString()
    private var layout = CTLineCreateWithAttributedString(NSAttributedString())
    private var lyric: Lyric?
    private var nextLine: Double?
    private var karaoke = false
    private var position = 0.0
    private var sampledAt = 0.0
    private var changedAt = ProcessInfo.processInfo.systemUptime
    private var animation: Timer?
    private var drawingMoves = false

    override var intrinsicContentSize: NSSize { NSSize(width: 464, height: 30) }

    func update(_ text: String, lyric: Lyric? = nil, nextLine: Double? = nil, karaoke: Bool = false,
                position: Double = 0, moving: Bool) {
        if bright.string != text {
            bright = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 17, weight: .medium),
                .foregroundColor: NSColor(white: 0.98, alpha: 1),
            ])
            let inactive = NSMutableAttributedString(attributedString: bright)
            inactive.addAttribute(.foregroundColor, value: NSColor(white: 0.45, alpha: 1),
                                  range: NSRange(location: 0, length: inactive.length))
            dim = inactive
            layout = CTLineCreateWithAttributedString(bright)
            changedAt = ProcessInfo.processInfo.systemUptime
        }
        self.lyric = lyric
        self.nextLine = nextLine
        self.karaoke = karaoke
        self.position = position
        sampledAt = ProcessInfo.processInfo.systemUptime
        drawingMoves = moving
        let animate = moving && ((karaoke && lyric != nil) || bright.size().width > bounds.width - 16)
        if animate && animation == nil {
            animation = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
                self?.needsDisplay = true
            }
        } else if !animate {
            animation?.invalidate()
            animation = nil
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let size = bright.size()
        let gap: CGFloat = 8
        let width = max(0, bounds.width - gap * 2)
        let overflow = max(0, size.width - width)
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = drawingMoves ? min(0.25, now - sampledAt) : 0
        let playhead = position + elapsed
        var litWidth: CGFloat = size.width
        if karaoke, let lyric {
            let progress = lyric.highlight(at: playhead, until: nextLine)
            let current = min(bright.length, progress.index + Int(progress.fraction))
            let fraction = CGFloat(progress.fraction - floor(progress.fraction))
            let left = CTLineGetOffsetForStringIndex(layout, current, nil)
            let right = CTLineGetOffsetForStringIndex(layout, min(bright.length, current + 1), nil)
            litWidth = max(0, min(size.width, left + (right - left) * fraction))
        }
        let lineElapsed = lyric.map { playhead - $0.time } ?? (drawingMoves ? now - changedAt : 0)
        let shift = karaoke && lyric != nil
            ? min(overflow, max(0, litWidth - width * 0.55))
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

final class LyricsApp: NSObject, NSApplicationDelegate {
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
    private var previousButton: PlaybackButton?
    private var playButton: PlaybackButton?
    private var nextButton: PlaybackButton?
    private var likeButton: PlaybackButton?
    private var modeButton: PlaybackButton?
    private var musicOptions: NSView?
    private var musicOptionsArrow: NSButton?
    private var playbackStrip: NSView?
    private var showsMusicOptions = false
    private var controls: NSView?
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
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
    private enum Player { case netEase, music }
    private var player: Player = .netEase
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
        demo ? CommandLine.arguments.contains("--karaoke-demo") : UserDefaults.standard.bool(forKey: karaokeKey)
    }
    private var usesMusic: Bool { UserDefaults.standard.bool(forKey: musicKey) }
    private var usesOnlineLyrics: Bool { UserDefaults.standard.bool(forKey: onlineLyricsKey) }
    private var musicToggle: NSMenuItem?
    private var onlineLyricsToggle: NSMenuItem?
    private var loginToggle: NSMenuItem?
    private var anchor = 0.0
    private var anchorTime = ProcessInfo.processInfo.systemUptime
    private var playing = false
    private var menuPlaying: Bool?
    private var liked = false
    private var requestedFavorite: Bool?
    private var favoriteRequest = 0
    private var favoriteConfirmationDeadline: TimeInterval?
    private var lastTrackPress = -Double.infinity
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
    private let playerCommands = DispatchQueue(label: "local.touchbar-lyrics.player-commands")
    private let modeReads = DispatchQueue(label: "local.touchbar-lyrics.mode-reads")
    private enum Adjustment { case brightness, volume }
    private var adjustment: Adjustment?
    private var hidden = false
    private struct SongLyrics {
        var ordinary: [Lyric] = []
        var wordTimed: [Lyric] = []

        func lines(karaoke: Bool) -> [Lyric] {
            if !wordTimed.isEmpty && (karaoke || ordinary.isEmpty) { return wordTimed }
            return ordinary
        }
    }
    private var songLyrics = SongLyrics()
    private var cache: [String: SongLyrics] = [:]
    private var lyricsAttempted = false
    private var lastStateRead = 0.0
    private let demo = CommandLine.arguments.contains("--demo")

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
        menu.addItem(withTitle: "在 Touch Bar 显示", action: #selector(reopenPanel), keyEquivalent: "").target = self
        menu.addItem(withTitle: "刷新状态", action: #selector(refreshStatus(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "校准歌词中轴…", action: #selector(startCalibration), keyEquivalent: "").target = self
        menu.addItem(withTitle: "收起 Touch Bar 歌词", action: #selector(hidePanel), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let karaoke = menu.addItem(withTitle: "KTV 跟唱模式", action: #selector(toggleKaraoke), keyEquivalent: "")
        karaoke.target = self
        karaoke.state = usesKaraoke ? .on : .off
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
            let precise = parseYRC("[0,6000](0,1000,0)晚风(1000,1200,0)轻轻(2200,1400,0)掠过(3600,2400,0)窗边")
            songLyrics = SongLyrics(ordinary: ordinary, wordTimed: precise + ordinary.dropFirst())
            anchorTime = ProcessInfo.processInfo.systemUptime
            playing = true
            selectedPlayMode = .repeatAll
            openPanel()
            if CommandLine.arguments.contains("--calibrate") {
                startCalibration()
            } else if CommandLine.arguments.contains("--control-strip") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.showControlStrip()
                }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        if !demo {
            let controlsTimer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in self?.syncPlayerControls() }
            controlsTimer.tolerance = 0.02
            netEaseTimer = controlsTimer
            RunLoop.main.add(controlsTimer, forMode: .common)
        }
        tick()
    }

    func applicationWillTerminate(_ notification: Notification) {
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
            songLyrics = SongLyrics(ordinary: parseLRC(musicEmbeddedLyrics))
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
        if touchBarAvailable { panel = bar }
    }

    @objc func hidePanel() {
        hidden = true
        controlStripState = nil
        calibrationOffset = nil
        dismiss()
    }

    @objc private func showControlStrip() {
        guard controlStripState == nil else { return }
        dismiss()
        controlStripState = .releasingLyrics(ProcessInfo.processInfo.systemUptime + 0.35)
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in self?.advanceControlStrip() }
        controlStripTimer = timer
        RunLoop.main.add(timer, forMode: .common)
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
        previousButton = nil
        playButton = nil
        nextButton = nil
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
            if action == #selector(previousTrack(_:)) { previousButton = control }
            if action == #selector(togglePlayback(_:)) { playButton = control }
            if action == #selector(nextTrack(_:)) { nextButton = control }
        }
        let optionsArrow = button("chevron.right", label: "展开音乐选项",
                                  frame: CGRect(x: 216, y: 0, width: 16, height: 30),
                                  action: #selector(toggleMusicOptions))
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
                                   action: #selector(toggleMusicOptions))
        makeStripButton(closeOptions, symbol: "Chevron")
        options.addSubview(like)
        options.addSubview(mode)
        options.addSubview(closeOptions)
        leftStrip.addSubview(options)
        musicOptions = options
        likeButton = like
        modeButton = mode
        updatePlayerGlyphs()
        row.addSubview(display)
        updateMusicOptions()

        let strip = controlStrip(at: rowWidth - stripWidth, separators: [16, 88, 160], in: row)
        var muted = ObjCBool(false)
        let hasMuteControl = LyricsReadMute(&muted)
        let system: [(String, String, String, CGFloat, Selector, Bool)] = [
            ("Brightness", "sun.max", "内建屏亮度", 18, #selector(showBrightness), LyricsReadBrightness() >= 0),
            ("Volume", "speaker.fill", "系统音量", 90, #selector(showVolume), LyricsReadVolume() >= 0),
            ("Mute", "speaker.slash.fill", muted.boolValue ? "取消静音" : "静音", 162,
             #selector(toggleMute), hasMuteControl),
        ]
        for (symbol, fallback, title, x, action, enabled) in system {
            let control = button(fallback, label: title,
                                 frame: CGRect(x: x, y: 0, width: 70, height: 30), action: action)
            makeStripButton(control, symbol: symbol)
            control.isEnabled = enabled || demo
            strip.addSubview(control)
        }
        let right = button("chevron.left", label: "显示 macOS 控制栏",
                           frame: CGRect(x: 0, y: 0, width: 16, height: 30),
                           action: #selector(showControlStrip))
        makeStripButton(right, symbol: "Chevron")
        strip.addSubview(right)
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

    @objc private func toggleMusicOptions() {
        showsMusicOptions.toggle()
        updateMusicOptions()
        if showsMusicOptions {
            refreshPlayerMenu()
            refreshPlayMode()
        }
    }

    private func updateMusicOptions() {
        musicOptions?.isHidden = !showsMusicOptions
        musicOptionsArrow?.isHidden = showsMusicOptions
        let visibleStripWidth = showsMusicOptions ? (musicOptions?.frame.maxX ?? stripWidth) : stripWidth
        playbackStrip?.setFrameSize(NSSize(width: visibleStripWidth, height: 30))
        let lyricCenter = rowWidth / 2 + CGFloat(lyricCenterOffset)
        let margin = stripWidth + 14
        let leftEdge = visibleStripWidth + 14
        let lyricWidth = 2 * min(lyricCenter - leftEdge, rowWidth - margin - lyricCenter)
        display.frame = CGRect(x: lyricCenter - lyricWidth / 2, y: 0, width: lyricWidth, height: 30)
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
        let value = slider.floatValue
        let applied = adjustment == .brightness ? LyricsSetBrightness(value) : LyricsSetVolume(value)
        if !applied { updateControls() }
    }

    @objc private func toggleMute() {
        guard !demo else { return }
        var muted = ObjCBool(false)
        if LyricsReadMute(&muted) && LyricsSetMute(!muted.boolValue) { updateControls() }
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
        if player == .music {
            sender.title = "正在刷新状态…"
            sender.isEnabled = false
            refreshMusic(manual: sender)
            return
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.netease.163music").isEmpty else {
            finishStatusRefresh(sender, mode: nil)
            return
        }
        sender.title = "正在刷新状态…"
        sender.isEnabled = false
        refreshPlayerMenu()
        refreshPlayMode(manual: sender)
    }

    private func finishStatusRefresh(_ item: NSMenuItem, mode: PlayMode?) {
        let feedback = mode.map { "刷新状态（已读回：\($0.title)）" } ?? "刷新状态（未读到模式）"
        item.title = feedback
        item.isEnabled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak item] in
            if item?.title == feedback { item?.title = "刷新状态" }
        }
    }

    private var visiblePlayMode: PlayMode? { requestedPlayMode ?? selectedPlayMode }

    private func refreshPlayMode(manual: NSMenuItem? = nil) {
        let force = manual != nil
        guard !demo, player == .netEase,
              force || (!readingPlayMode && ((showsMusicOptions && modeButton != nil) || requestedPlayMode != nil)) else { return }
        if !force { readingPlayMode = true }
        lastModeRead = ProcessInfo.processInfo.systemUptime
        let request = playModeRequest
        modeReads.async { [weak self] in
            guard let self else { return }
            let mode = self.modeReader.read(force: force).flatMap { PlayMode(rawValue: $0.0.playingMode) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let manual {
                    self.finishStatusRefresh(manual, mode: self.player == .netEase ? mode : nil)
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

    private func updatePlayerGlyphs() {
        let canPause = menuPlaying ?? playing
        playButton?.setGlyph(canPause ? "pause.fill" : "play.fill", label: canPause ? "暂停" : "播放")
        if requestedFavorite ?? liked {
            let label = player == .music ? "取消喜爱" : "取消喜欢"
            likeButton?.setGlyph("heart.fill", label: label, color: NSColor(srgbRed: 0.99, green: 0.23, blue: 0.31, alpha: 1))
        } else {
            likeButton?.setGlyph("heart", label: player == .music ? "标记为喜爱" : "喜欢歌曲")
        }
        let visibleMode = visiblePlayMode
        modeButton?.setGlyph(visibleMode?.symbol ?? "ellipsis", label: visibleMode?.title ?? "正在读取播放模式")
    }

    private func refreshPlayerMenu() {
        guard !demo, player == .netEase, !readingPlayerMenu else { return }
        readingPlayerMenu = true
        lastMenuRead = ProcessInfo.processInfo.systemUptime
        playerCommands.async { [weak self] in
            let state = LyricsReadPlayerMenuState()
            let sampledAt = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readingPlayerMenu = false
                guard self.player == .netEase else { return }
                let wasPlaying = self.menuPlaying
                let wasLiked = self.liked
                self.netEaseMenuPlaying = state.playing == .unknown ? nil : state.playing == .on
                self.menuPlaying = self.netEaseMenuPlaying
                if state.liked != .unknown { self.liked = state.liked == .on }
                let playbackChanged = self.netEaseMenuPlaying.map { $0 != self.playing } ?? false
                if playbackChanged, let playing = self.netEaseMenuPlaying {
                    self.setPlaybackRunning(playing, at: sampledAt)
                    self.playButton?.acknowledgeStateChange()
                    self.renderLyrics(at: ProcessInfo.processInfo.systemUptime)
                } else if self.menuPlaying != wasPlaying || self.liked != wasLiked {
                    self.updatePlayerGlyphs()
                }
                if self.liked != wasLiked && self.currentID != nil { self.likeButton?.acknowledgeStateChange() }
            }
        }
    }

    private func sendPlayerCommand(_ command: LyricsPlayerCommand, from sender: PlaybackButton) {
        sender.acknowledgePress()
        if command == .previous || command == .next {
            lastTrackPress = ProcessInfo.processInfo.systemUptime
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
        performPlayerCommand(command)
    }

    private func performPlayerCommand(_ command: LyricsPlayerCommand, completion: ((Bool) -> Void)? = nil) {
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
        previousButton = nil
        playButton = nil
        nextButton = nil
        likeButton = nil
        modeButton = nil
        musicOptions = nil
        musicOptionsArrow = nil
        playbackStrip = nil
        adjustment = nil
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
            if let manual { finishStatusRefresh(manual, mode: nil) }
            return
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty else {
            music = nil
            musicEmbeddedLyrics = ""
            if let manual { finishStatusRefresh(manual, mode: nil) }
            return
        }
        let priorID = music?.id
        let request = playModeRequest
        let favoriteRevision = favoriteRequest
        lastMusicRead = ProcessInfo.processInfo.systemUptime
        if !force { readingMusic = true }
        playerCommands.async { [weak self] in
            let snapshot = LyricsMusicPermission(false) == noErr
                ? LyricsReadMusicState(priorID).flatMap(MusicSnapshot.init) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let manual {
                    self.finishStatusRefresh(manual, mode: self.usesMusic ? snapshot?.mode : nil)
                } else {
                    self.readingMusic = false
                }
                guard self.usesMusic else { return }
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

    private func selectTrack(_ id: String?, flash: Bool = false) {
        guard currentID != id else { return }
        if flash && id != nil && currentID != nil &&
            ProcessInfo.processInfo.systemUptime - lastTrackPress >= 1.3 {
            previousButton?.acknowledgeStateChange()
            nextButton?.acknowledgeStateChange()
        }
        requestedFavorite = nil
        favoriteConfirmationDeadline = nil
        favoriteRequest += 1
        request?.cancel()
        currentID = id
        songLyrics = SongLyrics()
        lyricsAttempted = false
    }

    private func playbackPosition(at now: Double) -> Double {
        anchor + (playing ? max(0, now - anchorTime) : 0)
    }

    private func setPlaybackRunning(_ running: Bool, at now: Double) {
        guard running != playing else { return }
        anchor = playbackPosition(at: now)
        anchorTime = now
        playing = running
        updatePlayerGlyphs()
    }

    private func updatePlayback(at now: Double) {
        lastPlaybackUpdate = now
        let netEaseRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.netease.163music").isEmpty
        if !netEaseRunning { netEaseMenuPlaying = nil }
        let active = netEaseRunning && (netEaseMenuPlaying ?? LyricsAudioIsPlaying())
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let music,
           (music.playing && (!active || front == "com.apple.Music" || (player == .music && front != "com.netease.163music"))) ||
            (!active && (front == "com.apple.Music" || player == .music || !netEaseRunning)) {
            let previousMode = visiblePlayMode
            let samePlayer = player == .music
            let trackID = "music:\(music.id)"
            let isSameSong = currentID == trackID
            let playbackChanged = playing != music.playing
            let previousFavorite = requestedFavorite ?? liked
            let newFavorite = music.liked ?? (isSameSong ? liked : false)
            let changed = !samePlayer || playbackChanged || liked != newFavorite || selectedPlayMode != music.mode || !isSameSong
            if player != .music {
                playModeRequest += 1
                requestedPlayMode = nil
                playModeConfirmationDeadline = nil
            }
            player = .music
            anchor = music.position
            anchorTime = music.sampledAt
            playing = music.playing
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
            selectTrack(trackID, flash: samePlayer)
            if !lyricsAttempted {
                lyricsAttempted = true
                songLyrics = SongLyrics(ordinary: parseLRC(musicEmbeddedLyrics))
                if songLyrics.ordinary.isEmpty && usesOnlineLyrics { loadMusicLyrics(music) }
            }
            if changed || previousMode != visiblePlayMode || previousFavorite != (requestedFavorite ?? liked) {
                updatePlayerGlyphs()
            }
            if samePlayer && isSameSong {
                if playbackChanged { playButton?.acknowledgeStateChange() }
                if previousFavorite != (requestedFavorite ?? liked) { likeButton?.acknowledgeStateChange() }
                if previousMode != nil && previousMode != visiblePlayMode { modeButton?.acknowledgeStateChange() }
            }
            return
        }
        var newNetEasePosition = false
        if netEaseRunning && now - lastStateRead >= 0.8 {
            lastStateRead = now
            if let (state, record) = reader.read(), record != encryptedState {
                encryptedState = record
                netEaseTrack = state
                newNetEasePosition = true
            }
        }
        let playerChanged = player != .netEase
        if playerChanged {
            player = .netEase
            menuPlaying = netEaseMenuPlaying
            liked = false
            selectedPlayMode = nil
            playModeRequest += 1
            requestedPlayMode = nil
            playModeConfirmationDeadline = nil
            lastModeRead = -Double.infinity
            lastMenuRead = -Double.infinity
        }
        setPlaybackRunning(active, at: now)
        if playerChanged { updatePlayerGlyphs() }
        if netEaseRunning, let state = netEaseTrack {
            if playerChanged || currentID != state.id || (newNetEasePosition && active) {
                anchor = state.current
                anchorTime = now
            }
            selectTrack(state.id, flash: !playerChanged)
        } else {
            selectTrack(nil)
        }
        if !lyricsAttempted, let id = currentID { loadLyrics(id) }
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

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if !demo && now - lastPlaybackUpdate >= 0.8 {
            updatePlayback(at: now)
        }
        renderLyrics(at: now)
    }

    private func renderLyrics(at now: Double) {
        if netEaseIsFrontmost && calibrationOffset == nil && panel != nil { dismiss() }
        let position = playbackPosition(at: now)
        let lyrics = songLyrics.lines(karaoke: usesKaraoke)
        let index = lyrics.lastIndex(where: { $0.time <= position })
        let line = index.map { lyrics[$0] }
        let nextTime = index.flatMap { $0 + 1 < lyrics.count ? lyrics[$0 + 1].time : nil }
        let text: String
        if let line { text = line.text.isEmpty ? "♪" : line.text }
        else if player == .music, let music { text = music.title }
        else if currentID == nil { text = playing ? "等待网易云音乐播放信息…" : "音乐未在播放" }
        else if playing && lyrics.isEmpty { text = "等待同步歌词…" }
        else { text = "♪" }
        if (!lyrics.isEmpty || (player == .music && playing)) && panel == nil && controlStripState == nil &&
            !hidden && touchBarAvailable && !netEaseIsFrontmost {
            openPanel()
        }
        if controlStripState == nil && panel != nil && adjustment == nil && calibrationOffset == nil {
            let visibleLine = line.flatMap { $0.text.isEmpty ? nil : $0 }
            display.update(text, lyric: visibleLine, nextLine: nextTime, karaoke: usesKaraoke,
                           position: position, moving: playing && visibleLine != nil)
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
            return SongLyrics(ordinary: ordinary, wordTimed: precise)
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
        query.setValue("FreeKey Verse/0.3.3 (macOS lyrics utility)", forHTTPHeaderField: "User-Agent")
        fetchLyrics(query, id: id) { json in
            SongLyrics(ordinary: (json["syncedLyrics"] as? String).map(parseLRC) ?? [])
        }
    }

    private func fetchLyrics(_ query: URLRequest, id: String, parse: @escaping ([String: Any]) -> SongLyrics) {
        let session = URLSession(configuration: .ephemeral)
        request = session.dataTask(with: query) { [weak self] data, response, _ in
            defer { session.finishTasksAndInvalidate() }
            guard let data, data.count <= 1_048_576, (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            let parsed = parse(json)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard !id.hasPrefix("music:") || self.usesOnlineLyrics else { return }
                if self.cache.count >= 32 { self.cache.removeAll() }
                if !parsed.ordinary.isEmpty || !parsed.wordTimed.isEmpty { self.cache[id] = parsed }
                if self.currentID == id { self.songLyrics = parsed }
                NSLog("Lyrics parsed: %d line-timed and %d word-timed rows", parsed.ordinary.count, parsed.wordTimed.count)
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
    let fixture = parseLRC("[offset:100]\n[00:02.00][00:03.25]测试\n[00:09.00]")
    precondition(fixture.count == 3 && abs(fixture[1].time - 3.15) < 0.001 && fixture[2].text.isEmpty)
    let timed = parseYRC("[1000,2100](1000,1000,0)晚风(2200,900,0)吹过")
    precondition(timed.count == 1 && timed[0].text == "晚风吹过")
    precondition(timed[0].highlight(at: 1.5, until: nil).fraction == 1)
    precondition(timed[0].highlight(at: 2.1, until: nil).index == 2)
    precondition(timed[0].highlight(at: 3.1, until: nil).index == 4)
    precondition(abs(fixture[0].highlight(at: 2.525, until: fixture[1].time).fraction - 1) < 0.001)
    let player = NetEaseState<Playback>(marker: "lastPlaying", maxEncodedLength: 1_024) { $0.id != nil }.read()
    print("LRC and YRC timing checks passed. NetEase cached state readable: \(player != nil). NetEase audio active: \(LyricsAudioIsPlaying()).")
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
