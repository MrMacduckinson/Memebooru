import SwiftUI
import AVFoundation
import MemebooruCore

/// Cropping a picture, GIF or video (and trimming a video's ends); for sounds, `TrimEditor`.
/// Opens with plain borders already found; the frame can then be moved by its edges and corners or
/// typed in pixel by pixel. Zoomed in far, a pixel grid shows where each pixel is.
struct EditSheet: View {
    @Environment(Library.self) private var library
    let target: EditTarget
    static let desktopWidth: CGFloat = 980
    var body: some View {
        #if os(iOS)
        GeometryReader { geo in
            ScrollView {
                editor.environment(\.archiveLayout, ArchiveLayout(width: geo.size.width))
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Theme.background)
        }
        #else
        // The Mac sheet has its own width, even when opened from a narrow gallery window.
        editor.environment(\.archiveLayout, ArchiveLayout(width: Self.desktopWidth))
            .fixedSize(horizontal: false, vertical: true)
        #endif
    }

    @ViewBuilder private var editor: some View {
        if let s = library.editSource(target) {
            if s.kind == .audio { TrimEditor(target: target, source: s) } else { CropEditor(target: target, source: s) }
        } else {
            Text("This file can't be edited.").padding(Space.xl)
        }
    }
}

struct CropEditor: View {
    @State private var fields = EditFields()
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.compactLayout) private var compact
    let target: EditTarget
    let source: EditSource

    @State private var image: PlatformImage?
    @State private var size = PixelSize(width: 1, height: 1)
    @State private var rect = PixelRect(x: 0, y: 0, width: 1, height: 1)
    @State private var zoom: CGFloat = 1             // 1 = the whole picture fits
    @State private var pan: CGSize = .zero
    @State private var zoomAtPinch: CGFloat?
    /// The stage's size, to know how many points a pixel is.
    @State private var area: CGSize = CGSize(width: 600, height: 400)
    private var fit: CGFloat { min(area.width / CGFloat(size.width), area.height / CGFloat(size.height)) * 0.94 }
    @State private var drag: DragState?
    @State private var note = ""
    @State private var detection: UUID?
    // Videos: which moment is shown, and the stretch kept.
    @State private var scrub: Int64?
    @State private var duration: Int64 = 0
    @State private var trim = TimeRange(startMs: 0, endMs: 0)
    @State private var peaks: [Float]?
    @State private var loadingSound = false

    private struct DragState { var mode: Mode; var startRect: PixelRect; var startPan: CGSize }
    private enum Mode { case move, pan, edge(left: Bool, top: Bool, right: Bool, bottom: Bool) }

    private var full: PixelRect { PixelRect(x: 0, y: 0, width: size.width, height: size.height) }
    private var isVideo: Bool { source.kind == .video }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(alignment: .firstTextBaseline) {
                Text(isVideo ? "Crop and trim" : "Crop").dfont(22).foregroundStyle(Theme.text)
                Spacer()
                Text("\(rect.width) × \(rect.height) of \(size.width) × \(size.height)").zfont(12).foregroundStyle(Theme.muted).monospacedDigit()
            }
            Rule()
            let stack = compact ? AnyLayout(VStackLayout(spacing: Space.l)) : AnyLayout(HStackLayout(alignment: .top, spacing: Space.xl))
            stack {
                VStack(spacing: Space.s) {
                    stage.frame(maxWidth: .infinity, maxHeight: .infinity)
                    zoomBar
                }
                controls.frame(width: compact ? nil : 280)
            }
            if isVideo && duration > 0 {
                VStack(alignment: .leading, spacing: Space.xs) {
                    HStack(spacing: Space.m) {
                        SectionLabel(text: "Keep")
                        if peaks == nil { Text(loadingSound ? "Reading the sound…" : "No sound").zfont(11).foregroundStyle(Theme.muted) }
                        Spacer()
                        if peaks != nil {
                            LinkText(text: "Find quiet ends", size: 12) {
                                fields.clearTime()
                                Task { await findQuietEnds() }
                            }
                        }
                    }
                    bar
                        .disabled(image == nil)
                }
            }
            let status = Text(fields.error ?? note).zfont(12).foregroundStyle(fields.error == nil ? Theme.muted : Theme.danger)
            if compact && (fields.error != nil || !note.isEmpty) { status }
            HStack {
                if !compact { status }
                Spacer()
                GlassButton(title: "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                GlassButton(title: "Apply", symbol: "checkmark", prominent: true) {
                    guard fields.finishMargin("Left", value: marginBinding(\.left)),
                          fields.finishMargin("Right", value: marginBinding(\.right)),
                          fields.finishMargin("Top", value: marginBinding(\.top)),
                          fields.finishMargin("Bottom", value: marginBinding(\.bottom)), bar.finishTyping() else { return }
                    library.applyEdit(target, currentEdit)
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(image == nil)
            }
        }
        .padding(compact ? Space.m : Space.xl)
        #if os(macOS)
        .frame(minWidth: EditSheet.desktopWidth, minHeight: 680)
        #endif
        .background(Theme.background)
        .task { await start() }
        .task(id: scrub) {
            guard let scrub, duration > 0 else { return }
            // Avoid queuing a full-resolution decode for every mouse movement.
            do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
            await loadFrame(at: Double(min(scrub, duration - 1)) / Double(duration))
        }
    }

    private var bar: TrimBar {
        TrimBar(fields: fields, durationMs: duration, range: $trim, peaks: peaks) { ms in scrub = ms }
    }

    private var currentEdit: MediaEdit? {
        let c = rect == full ? nil : rect
        let t = isVideo ? Self.trimToKeep(trim, duration: duration, previous: source.edit?.trim) : nil
        let e = MediaEdit(crop: c, trim: t)
        return e.isEmpty ? nil : e
    }

    static func trimToKeep(_ trim: TimeRange, duration: Int64, previous: TimeRange?) -> TimeRange? {
        // A failed duration probe must not silently undo an earlier trim when only cropping.
        guard duration > 0 else { return previous }
        return trim.startMs > 0 || trim.endMs < duration ? trim : nil
    }

    private func start() async {
        if isVideo, let d = await library.durationMs(source), d > 0, !Task.isCancelled {
            duration = d
            trim = source.edit?.trim ?? TimeRange(startMs: 0, endMs: d)
            Task { await loadSound() }
        }
        guard !Task.isCancelled else { return }
        await loadFrame(at: 0.1)
        guard !Task.isCancelled, image != nil else { return }
        if let c = source.edit?.crop {
            rect = c.clamped(width: size.width, height: size.height)
            note = "Cropped earlier; change it, or choose No crop."
        } else {
            await detect()
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "editCorner") { focus(onX: rect.x, y: rect.y) }   // screenshots of the pixel grid
        #endif
    }

    /// The video's sound as a waveform under the Keep bar (loud moments tall).
    private func loadSound() async {
        loadingSound = true
        defer { loadingSound = false }
        if let w = await library.waveform(source, count: 4000), !w.peaks.isEmpty, (w.peaks.max() ?? 0) > 0 { peaks = w.peaks }
    }

    private func findQuietEnds() async {
        let before = trim
        let result = await library.detectSilence(source)
        guard !Task.isCancelled, trim == before else { return }
        if let r = result {
            trim = r
            note = "Cut \(TimeField.format(r.startMs)) of quiet at the start and \(TimeField.format(duration - r.endMs)) at the end."
        } else {
            note = "No quiet ends found."
        }
    }

    private func loadFrame(at fraction: Double) async {
        let frame = await library.editFrame(source, at: fraction)
        guard !Task.isCancelled else { return }
        guard let f = frame else { note = "Couldn't read this file."; return }
        let first = image == nil
        image = f.image; size = f.size
        if first { rect = full }
    }

    private func detect() async {
        let request = UUID()
        detection = request
        let result = await library.detectBorders(source)
        guard !Task.isCancelled, detection == request else { return }
        detection = nil
        if let result {
            let r = result.clamped(width: size.width, height: size.height)
            rect = r
            note = "Cut plain borders: \(r.x) left, \(r.y) top, \(size.width - r.x - r.width) right, \(size.height - r.y - r.height) bottom."
        } else {
            rect = full
            note = "No plain borders found — drag the edges to crop."
        }
    }

    // MARK: Stage

    /// Once the picture is panned outside the canvas there are no grid lines to draw.
    nonisolated static func gridLines(origin: CGFloat, extent: CGFloat, scale: CGFloat, pixels: Int) -> ClosedRange<Int>? {
        guard scale >= 8, extent > 0, pixels > 0, origin < extent, origin + scale * CGFloat(pixels) > 0,
              let first = Int(exactly: max(0, (-origin / scale).rounded(.down))),
              let last = Int(exactly: min(CGFloat(pixels), ((extent - origin) / scale).rounded(.up))),
              first <= last, last - first < 600 else { return nil }
        return first...last
    }

    private var stage: some View {
        GeometryReader { geo in
            let fit = min(geo.size.width / CGFloat(size.width), geo.size.height / CGFloat(size.height)) * 0.94
            let s = fit * zoom
            let ox = (geo.size.width - CGFloat(size.width) * s) / 2 + pan.width
            let oy = (geo.size.height - CGFloat(size.height) * s) / 2 + pan.height
            let r = CGRect(x: ox + CGFloat(rect.x) * s, y: oy + CGFloat(rect.y) * s, width: CGFloat(rect.width) * s, height: CGFloat(rect.height) * s)
            ZStack(alignment: .topLeading) {
                Color(hex: 0x2B302C)
                if let image {
                    Image(platform: image)
                        .interpolation(s >= 3 ? .none : .high)          // close up: real pixels, not a blur
                        .resizable()
                        .frame(width: CGFloat(size.width) * s, height: CGFloat(size.height) * s)
                        .offset(x: ox, y: oy)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                }
                Canvas { ctx, area in
                    // Everything outside the frame dimmed.
                    var outside = Path(CGRect(origin: .zero, size: area))
                    outside.addRect(r)
                    ctx.fill(outside, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                    // Pixel grid, once a pixel is big enough to see.
                    if let xs = Self.gridLines(origin: ox, extent: area.width, scale: s, pixels: size.width),
                       let ys = Self.gridLines(origin: oy, extent: area.height, scale: s, pixels: size.height) {
                        var grid = Path()
                        let visible = CGRect(x: ox, y: oy, width: CGFloat(size.width) * s, height: CGFloat(size.height) * s)
                            .intersection(CGRect(origin: .zero, size: area))
                        for i in xs {
                            let x = ox + CGFloat(i) * s
                            grid.move(to: CGPoint(x: x, y: visible.minY)); grid.addLine(to: CGPoint(x: x, y: visible.maxY))
                        }
                        for j in ys {
                            let y = oy + CGFloat(j) * s
                            grid.move(to: CGPoint(x: visible.minX, y: y)); grid.addLine(to: CGPoint(x: visible.maxX, y: y))
                        }
                        // Dark and light together, so the lines show on any colour.
                        ctx.stroke(grid, with: .color(.black.opacity(0.45)), lineWidth: 1)
                        ctx.stroke(grid, with: .color(.white.opacity(0.45)), lineWidth: 0.5)
                    }
                    // The frame, its thirds, its handles.
                    ctx.stroke(Path(r), with: .color(.white), lineWidth: 1.5)
                    var thirds = Path()
                    for k in 1...2 {
                        let fx = r.minX + r.width * CGFloat(k) / 3, fy = r.minY + r.height * CGFloat(k) / 3
                        thirds.move(to: CGPoint(x: fx, y: r.minY)); thirds.addLine(to: CGPoint(x: fx, y: r.maxY))
                        thirds.move(to: CGPoint(x: r.minX, y: fy)); thirds.addLine(to: CGPoint(x: r.maxX, y: fy))
                    }
                    ctx.stroke(thirds, with: .color(.white.opacity(0.3)), lineWidth: 0.5)
                    for p in handlePoints(r) {
                        let h = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
                        ctx.fill(Path(h), with: .color(.white)); ctx.stroke(Path(h), with: .color(.black.opacity(0.5)), lineWidth: 1)
                    }
                }
                // As large as the view, not as the zoomed picture (which can be tens of thousands of points).
                .frame(width: geo.size.width, height: geo.size.height)
                .allowsHitTesting(false)
                if detection != nil { MBSpinner(size: 22, color: .white).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { v in onDrag(v, r: r, s: s) }
                .onEnded { _ in drag = nil })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { v in
                    let base = zoomAtPinch ?? zoom
                    if zoomAtPinch == nil { zoomAtPinch = zoom }
                    setZoom(base * v.magnification)
                }
                .onEnded { _ in zoomAtPinch = nil })
            .onTapGesture(count: 2) { setZoom(zoom > 1.01 ? 1 : 4) }
        }
        .frame(minHeight: 360)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { area = $0 }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border))
    }

    private func handlePoints(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
         CGPoint(x: r.minX, y: r.midY), CGPoint(x: r.maxX, y: r.midY),
         CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
    }

    private func onDrag(_ v: DragGesture.Value, r: CGRect, s: CGFloat) {
        guard image != nil, s.isFinite, s > 0 else { return }
        if drag == nil {
            // What was grabbed: an edge / corner (within 10 pt), the inside, or the picture around it.
            let p = v.startLocation, near: CGFloat = 10
            let l = abs(p.x - r.minX) < near, rt = abs(p.x - r.maxX) < near
            let t = abs(p.y - r.minY) < near, b = abs(p.y - r.maxY) < near
            let inY = p.y > r.minY - near && p.y < r.maxY + near, inX = p.x > r.minX - near && p.x < r.maxX + near
            let mode: Mode
            if (l || rt) && inY || (t || b) && inX { mode = .edge(left: l && inY, top: t && inX, right: rt && inY, bottom: b && inX) }
            else if r.contains(p) { mode = .move }
            else { mode = .pan }
            switch mode {
            case .pan: break
            case .move, .edge: fields.clearMargins(); note = ""
            }
            drag = DragState(mode: mode, startRect: rect, startPan: pan)
        }
        guard let d = drag else { return }
        let dx = Int((v.translation.width / s).rounded()), dy = Int((v.translation.height / s).rounded())
        let o = d.startRect
        switch d.mode {
        case .pan:
            pan = CGSize(width: d.startPan.width + v.translation.width, height: d.startPan.height + v.translation.height)
        case .move:
            detection = nil
            rect = PixelRect(x: min(max(0, o.x + dx), size.width - o.width), y: min(max(0, o.y + dy), size.height - o.height),
                             width: o.width, height: o.height)
        case .edge(let left, let top, let right, let bottom):
            detection = nil
            var x0 = o.x, y0 = o.y, x1 = o.x + o.width, y1 = o.y + o.height
            if left { x0 = min(max(0, o.x + dx), x1 - 1) }
            if right { x1 = max(min(size.width, x1 + dx), x0 + 1) }
            if top { y0 = min(max(0, o.y + dy), y1 - 1) }
            if bottom { y1 = max(min(size.height, y1 + dy), y0 + 1) }
            rect = PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
    }

    /// Zooms around the middle of the view (what's in the middle stays there).
    private func setZoom(_ z: CGFloat) {
        let new = min(max(1, z), 200)
        pan = CGSize(width: pan.width * new / zoom, height: pan.height * new / zoom)
        zoom = new
    }

    /// Zooms in on a point of the picture (a corner of the frame), close enough that a pixel is 20 points.
    private func focus(onX x: Int, y: Int) {
        zoom = min(200, max(1, 20 / max(fit, 0.0001)))
        let s = fit * zoom
        pan = CGSize(width: (CGFloat(size.width) / 2 - CGFloat(x)) * s, height: (CGFloat(size.height) / 2 - CGFloat(y)) * s)
    }

    private var zoomBar: some View {
        let stack = compact ? AnyLayout(FlowLayout(spacing: Space.s, lineSpacing: Space.s))
                            : AnyLayout(HStackLayout(spacing: Space.m))
        return stack {
            GlassIconButton(symbol: "minus.magnifyingglass") { setZoom(zoom / 2) }.help("Zoom out")
            GlassIconButton(symbol: "plus.magnifyingglass") { setZoom(zoom * 2) }.help("Zoom in (pinch works too; double-click toggles)")
            GlassButton(title: "Fit") { zoom = 1; pan = .zero }
            Text(zoom <= 1.001 ? "Whole picture" : String(format: "%.0f×", zoom)).zfont(11).foregroundStyle(Theme.muted).monospacedDigit()
            if !compact {
                Spacer()
                Text("Look closely at").zfont(11).foregroundStyle(Theme.muted)
            }
            GlassButton(title: "Top left") { focus(onX: rect.x, y: rect.y) }
            GlassButton(title: "Bottom right") { focus(onX: rect.x + rect.width, y: rect.y + rect.height) }
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            SectionLabel(text: "Cut off, in pixels")
            FlowLayout(spacing: Space.m, lineSpacing: Space.s) {
                MarginField(fields: fields, title: "Left", value: marginBinding(\.left))
                MarginField(fields: fields, title: "Right", value: marginBinding(\.right))
                MarginField(fields: fields, title: "Top", value: marginBinding(\.top))
                MarginField(fields: fields, title: "Bottom", value: marginBinding(\.bottom))
            }
            Text("Drag the frame's edges or corners, or the frame itself; drag outside it to move the picture. Pinch or the magnifiers zoom; close up, every pixel shows.")
                .zfont(11).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Space.s) {
                GlassButton(title: "Find plain borders", symbol: "wand.and.rays") {
                    fields.clearMargins()
                    Task { await detect() }
                }.disabled(detection != nil || image == nil)
                GlassButton(title: "No crop", symbol: "arrow.uturn.backward") {
                    fields.clearMargins()
                    detection = nil; rect = full; note = "The whole picture is kept."
                }.disabled(image == nil)
            }
            if source.edit != nil {
                LinkText(text: "Undo all edits (back to the original)", color: Theme.danger, size: 12) { library.applyEdit(target, nil) }
            }
            Spacer(minLength: 0)
        }
    }

    private struct Margins { var left: Int; var top: Int; var right: Int; var bottom: Int }

    private var margins: Margins {
        Margins(left: rect.x, top: rect.y, right: size.width - rect.x - rect.width, bottom: size.height - rect.y - rect.height)
    }

    private func marginBinding(_ k: WritableKeyPath<Margins, Int>) -> Binding<Int> {
        Binding(get: { margins[keyPath: k] }, set: { v in
            var m = margins
            m[keyPath: k] = max(0, v)
            // Never less than one pixel left in either direction.
            let w = size.width - m.left - m.right, h = size.height - m.top - m.bottom
            guard image != nil, w >= 1, h >= 1 else { return }
            detection = nil
            note = ""
            rect = PixelRect(x: m.left, y: m.top, width: w, height: h)
        })
    }
}

/// "Left [ 24 ] − +" — a number of pixels, typed or stepped one at a time.
private struct MarginField: View {
    let fields: EditFields
    let title: String
    @Binding var value: Int
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).zfont(11, .bold).foregroundStyle(Theme.muted)
            HStack(spacing: Space.xs) {
                TextField("", text: fields.binding(title, showing: "\(value)"))
                    .textFieldStyle(.plain).zfont(13).monospacedDigit().frame(width: 52)
                    .accessibilityLabel(title)
                    .focused($focused).fieldChrome(focused: focused)
                    .onSubmit { _ = fields.finishMargin(title, value: $value) }
                    .onChange(of: focused) { _, f in
                        if !f { _ = fields.finishMargin(title, value: $value, discardInvalid: true) }
                    }
                Stepper(title, onIncrement: { step(1) }, onDecrement: { step(-1) }).labelsHidden()
            }
        }
    }

    private func step(_ delta: Int) {
        guard fields.finishMargin(title, value: $value) else { return }
        value = max(0, value + delta)
    }
}
