import SwiftUI
import AVFoundation
import Combine
import MemebooruCore

// A button can run before SwiftUI publishes the new focus. Keep typed values in the sheet itself.
@MainActor @Observable final class EditFields {
    private var drafts: [String: String] = [:]
    private var invalid: String?
    var error: String? { invalid.map { "Check the \($0) value." } }

    func discard(_ title: String) {
        guard drafts.removeValue(forKey: title) != nil else { return }
        if invalid == title { invalid = nil }
    }

    func clearTime() { ["Start", "End"].forEach { discard($0) } }
    func clearMargins() { ["Left", "Right", "Top", "Bottom"].forEach { discard($0) } }

    func binding(_ title: String, showing value: String) -> Binding<String> {
        Binding(get: { self.drafts[title] ?? value }, set: {
            self.drafts[title] = $0
            if self.invalid == title { self.invalid = nil }
        })
    }

    func finish(_ title: String, discardInvalid: Bool = false, apply: (String) -> Bool) -> Bool {
        guard let text = drafts[title] else { return true }
        guard apply(text) || discardInvalid else {
            invalid = title
            return false
        }
        discard(title)
        return true
    }

    func finishTime(_ title: String, value: Binding<Int64>, discardInvalid: Bool = false) -> Bool {
        finish(title, discardInvalid: discardInvalid) { text in
            guard let ms = TimeField.parse(text) else { return false }
            value.wrappedValue = ms
            return value.wrappedValue == ms
        }
    }

    func finishMargin(_ title: String, value: Binding<Int>, discardInvalid: Bool = false) -> Bool {
        finish(title, discardInvalid: discardInvalid) { text in
            guard let pixels = Int(text.trimmingCharacters(in: .whitespaces)), pixels >= 0 else { return false }
            value.wrappedValue = pixels
            return value.wrappedValue == pixels
        }
    }
}

/// The stretch of a video or sound to keep: a bar (with the waveform for sounds) and two handles,
/// zoomable so the ends can be put to the millisecond; the times can be typed too.
struct TrimBar: View {
    let fields: EditFields
    let durationMs: Int64
    @Binding var range: TimeRange
    let peaks: [Float]?
    /// Where the playhead is (or nil); also told when a handle moves, to show that moment.
    var playhead: Int64? = nil
    var onScrub: (Int64) -> Void = { _ in }

    @State private var zoom: CGFloat = 1
    @State private var grabbed: Bool?        // true = start handle, false = end handle

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            GeometryReader { outer in
                let width = max(outer.size.width, outer.size.width * zoom)
                ScrollView(.horizontal, showsIndicators: zoom > 1) {
                    bar(width: width, height: outer.size.height)
                }
            }
            .frame(height: peaks == nil ? 44 : 96)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(hex: 0x2B302C)))
            .clipShape(RoundedRectangle(cornerRadius: 4))

            FlowLayout(spacing: Space.m, lineSpacing: Space.s) {
                TimeField(fields: fields, title: "Start", ms: startValue)
                TimeField(fields: fields, title: "End", ms: endValue)
                Text("Keeps \(TimeField.format(range.durationMs)) of \(TimeField.format(durationMs))").zfont(11).foregroundStyle(Theme.muted)
                HStack(spacing: Space.s) {
                    GlassIconButton(symbol: "minus.magnifyingglass") { zoom = max(1, zoom / 2) }.help("Zoom out")
                    GlassIconButton(symbol: "plus.magnifyingglass") { zoom = min(256, zoom * 2) }.help("Zoom in, to place the ends to the millisecond")
                    Text(zoom <= 1 ? "Whole" : "\(Int(zoom))×").zfont(11).foregroundStyle(Theme.muted).monospacedDigit().fixedSize().frame(minWidth: 40, alignment: .leading)
                }
            }
        }
    }

    static func time(at x: CGFloat, width: CGFloat, duration: Int64) -> Int64? {
        guard width.isFinite, width > 0, x.isFinite, duration > 0 else { return nil }
        if x >= width { return duration }
        return Int64(exactly: (max(0, x) / width * CGFloat(duration)).rounded(.down))
    }

    private var startValue: Binding<Int64> { Binding(get: { range.startMs }, set: { enter(start: true, ms: $0) }) }
    private var endValue: Binding<Int64> { Binding(get: { range.endMs }, set: { enter(start: false, ms: $0) }) }

    func finishTyping() -> Bool {
        fields.finishTime("Start", value: startValue) && fields.finishTime("End", value: endValue)
    }

    // Dragging can clamp to an endpoint. Reject an invalid typed value without moving the handle.
    func enter(start: Bool, ms: Int64) {
        guard ms >= 0, ms <= durationMs, start ? ms < range.endMs : ms > range.startMs else { return }
        move(start: start, to: ms)
    }

    private func move(start: Bool, to ms: Int64) {
        if start { range.startMs = min(max(0, ms), range.endMs - 1) }
        else { range.endMs = max(min(durationMs, ms), range.startMs + 1) }
        onScrub(start ? range.startMs : range.endMs)
    }

    private func bar(width: CGFloat, height: CGFloat) -> some View {
        let k = width / CGFloat(max(1, durationMs))
        let x0 = CGFloat(range.startMs) * k, x1 = CGFloat(range.endMs) * k
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                guard size.width > 0, size.height > 0 else { return }
                if let peaks, !peaks.isEmpty {
                    // Each bar as tall as the loudest moment in its stretch, against the loudest of all
                    // (so a quiet recording still shows its shape); more bars as it's zoomed in.
                    let step = max(1, Int(CGFloat(peaks.count) / max(1, size.width)))
                    let top = max(peaks.max() ?? 1, 0.0001)
                    var p = Path()
                    for i in stride(from: 0, to: peaks.count, by: step) {
                        let x = CGFloat(i) / CGFloat(peaks.count) * size.width
                        let loudest = peaks[i..<min(peaks.count, i + step)].max() ?? 0
                        let h = max(1, CGFloat(loudest / top) * (size.height - 8))
                        p.addRect(CGRect(x: x, y: (size.height - h) / 2, width: max(1, size.width / CGFloat(peaks.count) * CGFloat(step) - 0.5), height: h))
                    }
                    ctx.fill(p, with: .color(Color(hex: 0xA8C99A)))
                } else {
                    ctx.fill(Path(CGRect(x: 0, y: size.height / 2 - 2, width: size.width, height: 4)), with: .color(Color(hex: 0xA8C99A)))
                }
                // Cut parts dimmed.
                ctx.fill(Path(CGRect(x: 0, y: 0, width: x0, height: size.height)), with: .color(.black.opacity(0.6)))
                ctx.fill(Path(CGRect(x: x1, y: 0, width: size.width - x1, height: size.height)), with: .color(.black.opacity(0.6)))
                ctx.stroke(Path(CGRect(x: x0, y: 0.5, width: x1 - x0, height: size.height - 1)), with: .color(.white), lineWidth: 1.5)
                for x in [x0, x1] { ctx.fill(Path(CGRect(x: x - 3, y: 0, width: 6, height: size.height)), with: .color(.white)) }
                if let playhead { let x = CGFloat(playhead) * k; ctx.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height)), with: .color(Theme.accent)) }
            }
            .frame(width: width, height: height)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
                if grabbed == nil {
                    grabbed = abs(v.startLocation.x - x0) <= abs(v.startLocation.x - x1)
                    fields.discard(grabbed == true ? "Start" : "End")
                }
                guard let ms = Self.time(at: v.location.x, width: width, duration: durationMs) else { return }
                move(start: grabbed == true, to: ms)
            }
            .onEnded { _ in grabbed = nil })
    }
}

/// "1:02.345" — minutes, seconds and milliseconds; typed the same way.
struct TimeField: View {
    @Environment(\.zoom) private var fontZoom
    let fields: EditFields
    let title: String
    @Binding var ms: Int64
    @FocusState private var focused: Bool

    static func format(_ ms: Int64) -> String {
        let t = max(0, ms)
        return String(format: "%lld:%02lld.%03lld", t / 60_000, (t / 1000) % 60, t % 1000)
    }
    static func parse(_ s: String) -> Int64? {
        let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let sec = Double(parts.last!.replacingOccurrences(of: ",", with: ".")) else { return nil }
        let min = parts.count == 2 ? Double(parts[0]) ?? -1 : 0
        guard min >= 0, sec >= 0 else { return nil }
        return Int64(exactly: ((min * 60 + sec) * 1000).rounded())
    }

    var body: some View {
        HStack(spacing: Space.xs) {
            Text(title).zfont(11, .bold).foregroundStyle(Theme.muted)
            TextField("", text: fields.binding(title, showing: Self.format(ms)))
                .textFieldStyle(.plain).zfont(12).monospacedDigit().frame(width: 82 * max(1, fontZoom))
                .accessibilityLabel(title)
                .focused($focused).fieldChrome(focused: focused)
                .onSubmit { _ = fields.finishTime(title, value: $ms) }
                .onChange(of: focused) { _, f in
                    if !f { _ = fields.finishTime(title, value: $ms, discardInvalid: true) }
                }
        }
    }
}

/// A separate item for each audition keeps late notifications from stopping a replay.
@MainActor @Observable
final class TrimPreview {
    let player = AVPlayer()
    private(set) var playhead: Int64?
    private(set) var playingRange: TimeRange?
    var playing: Bool { playhead != nil }
    @ObservationIgnored private var observer: Any?

    func play(_ url: URL, range: TimeRange) {
        stop()
        let item = AVPlayerItem(url: url)
        item.forwardPlaybackEndTime = CMTime(value: range.endMs, timescale: 1000)
        player.replaceCurrentItem(with: item)
        playingRange = range
        playhead = range.startMs
        let start = CMTime(value: range.startMs, timescale: 1000)
        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        let current = ObjectIdentifier(item)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 50, timescale: 1000), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, let item = self.player.currentItem, ObjectIdentifier(item) == current,
                      let ms = Int64(exactly: (time.seconds * 1000).rounded()) else { return }
                self.playhead = max(range.startMs, min(ms, range.endMs))
            }
        }
        player.play()
    }

    func ended(_ item: AVPlayerItem) {
        if item === player.currentItem { stop() }
    }

    func stop() {
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        if let observer { player.removeTimeObserver(observer); self.observer = nil }
        player.replaceCurrentItem(with: nil)
        playingRange = nil
        playhead = nil
    }
}

/// Trimming a sound: its waveform, the quiet ends already found, a player for the kept part.
struct TrimEditor: View {
    @State private var fields = EditFields()
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.compactLayout) private var compact
    let target: EditTarget
    let source: EditSource

    @State private var peaks: [Float] = []
    @State private var duration: Int64 = 0
    @State private var range = TimeRange(startMs: 0, endMs: 1)
    @State private var note = ""
    @State private var working = true
    @State private var preview = TrimPreview()

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(alignment: .firstTextBaseline) {
                Text("Trim").dfont(22).foregroundStyle(Theme.text)
                Spacer()
                if working { MBSpinner() }
            }
            Rule()
            if duration > 0 {
                bar
            } else if !working {
                Text("Couldn't read the sound in this file.").zfont(12).foregroundStyle(Theme.muted)
            }
            FlowLayout(spacing: Space.s, lineSpacing: Space.s) {
                GlassButton(title: preview.playing ? "Stop" : "Play what's kept", symbol: preview.playing ? "stop.fill" : "play.fill") {
                    if preview.playing { preview.stop() } else if bar.finishTyping() { preview.play(source.url, range: range) }
                }.disabled(duration == 0)
                GlassButton(title: "Find quiet ends", symbol: "wand.and.rays") {
                    fields.clearTime()
                    Task { await detect() }
                }.disabled(working || duration == 0)
                GlassButton(title: "Keep it all", symbol: "arrow.uturn.backward") {
                    fields.clearTime()
                    range = TimeRange(startMs: 0, endMs: duration); note = "The whole sound is kept."
                }.disabled(duration == 0 || working)
                if source.edit != nil {
                    LinkText(text: "Undo all edits (back to the original)", color: Theme.danger, size: 12) { library.applyEdit(target, nil) }
                }
            }
            Spacer(minLength: 0)
            let status = Text(fields.error ?? note).zfont(12).foregroundStyle(fields.error == nil ? Theme.muted : Theme.danger)
            if compact && (fields.error != nil || !note.isEmpty) { status }
            HStack {
                if !compact { status }
                Spacer()
                GlassButton(title: "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                GlassButton(title: "Apply", symbol: "checkmark", prominent: true) {
                    guard bar.finishTyping() else { return }
                    let whole = range.startMs <= 0 && range.endMs >= duration
                    library.applyEdit(target, whole ? nil : MediaEdit(trim: range))
                }
                .keyboardShortcut(.defaultAction).disabled(duration == 0)
            }
        }
        #if os(macOS)
        .padding(Space.xl)
        .frame(minWidth: 820, minHeight: 360)
        #else
        .padding(Space.m)
        #endif
        .background(Theme.background)
        .task { await start() }
        .onChange(of: range) { if preview.playing, preview.playingRange != range { preview.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: DispatchQueue.main)) { event in
            if let item = event.object as? AVPlayerItem { preview.ended(item) }
        }
        .onReceive(preview.player.publisher(for: \.currentItem).compactMap { $0?.publisher(for: \.status) }
            .switchToLatest().receive(on: DispatchQueue.main)) { status in
            if status == .failed, preview.player.currentItem?.status == .failed {
                preview.stop()
                note = "Couldn't play this sound."
            }
        }
        .onDisappear { preview.stop() }
    }

    private var bar: TrimBar {
        TrimBar(fields: fields, durationMs: duration, range: $range, peaks: peaks, playhead: preview.playhead)
    }

    private func start() async {
        guard let w = await library.waveform(source, count: 4000), w.durationMs > 0, !Task.isCancelled else { working = false; return }
        peaks = w.peaks; duration = w.durationMs
        range = source.edit?.trim ?? TimeRange(startMs: 0, endMs: w.durationMs)
        if source.edit?.trim != nil { note = "Trimmed earlier; change it, or choose Keep it all."; working = false } else { await detect() }
    }

    private func detect() async {
        working = true
        defer { working = false }
        let before = range
        let result = await library.detectSilence(source)
        guard !Task.isCancelled, range == before else { return }
        if let r = result {
            range = r
            note = "Cut \(TimeField.format(r.startMs)) of quiet at the start and \(TimeField.format(duration - r.endMs)) at the end."
        } else {
            note = "No quiet ends found — drag the handles to trim."
        }
    }
}
