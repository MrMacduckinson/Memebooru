import SwiftUI
import AVKit
import MemebooruCore

/// Post page with the artwork and its annotations side by side.
struct MemeDetailView: View {
    @Environment(Library.self) private var library
    @Environment(\.zoom) private var zoom
    @State private var meme: Meme
    @State private var tags: [Tag]
    private var id: MemeID { meme.id }
    @State private var generalLine = ""
    @State private var metaLine = ""
    @State private var textExact: String
    @State private var textVerbatim: String
    @State private var context: String
    @State private var editingTags = false
    @State private var showOriginal = false
    @State private var keepOriginalOnConvert = true
    @State private var exporting = false

    init(meme: Meme, tags: [Tag]) {
        _meme = State(initialValue: meme)
        _tags = State(initialValue: tags)
        _textExact = State(initialValue: meme.textExact ?? "")
        _textVerbatim = State(initialValue: meme.textVerbatim ?? "")
        _context = State(initialValue: meme.context ?? "")
    }

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.l) {
                        breadcrumb(meme)
                        columns(geo)
                    }
                    .pageInsets()
                }
                // A reply opens on the tweet itself, with its thread a scroll up.
                .task(id: id) {
                    guard meme.kind == .tweet, !library.replyAncestors(of: id).isEmpty else { return }
                    try? await Task.sleep(for: .milliseconds(30))
                    proxy.scrollTo(TweetThreadView.focalID, anchor: .top)
                }
            }
        }
        .pageBackground()
        .task {
            if UserDefaults.standard.bool(forKey: "openExport") { exporting = true }
        }
    }

    private func columns(_ geo: GeometryProxy) -> some View {
        let wide = geo.size.width >= 760
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: Space.xxl))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: Space.l))
        let main = mainColumn(meme, geo, wide: wide)
        let side = sideColumn(meme, wide: wide)
            .frame(width: wide ? sideWidth : nil)
            .frame(maxWidth: wide ? nil : .infinity, alignment: .leading)
            .metadataPanel()
        return layout { main; side }
    }

    private func editTags() {
        generalLine = tags.filter { $0.kind == .normal }.map(\.name).joined(separator: " ")
        metaLine = tags.filter { $0.kind == .meta }.map(\.name).joined(separator: " ")
        editingTags = true
    }

    @discardableResult
    private func saveFields() -> Bool {
        var m = meme
        m.textExact = textExact.isEmpty ? nil : textExact
        m.textVerbatim = textVerbatim.isEmpty ? nil : textVerbatim
        m.context = context.isEmpty ? nil : context
        guard library.update(m) else { return false }
        meme = library.meme(id) ?? meme
        return true
    }

    private func saveTags() {
        guard library.setTags(id, normal: generalLine, meta: metaLine) else { return }
        editingTags = false
        tags = library.tags(of: id)
    }

    // MARK: Main column

    private var sideWidth: CGFloat { Theme.detailSidebarWidth * min(zoom, 1.2) }

    private func breadcrumb(_ meme: Meme) -> some View {
        HStack(spacing: Space.xs) {
            LinkText(text: "← Posts", size: 14, weight: .bold) { library.popDetail() }.accessibilityIdentifier("postBack")
            Text("/").zfont(12).foregroundStyle(Theme.faint)
            LinkText(text: meme.kind.categoryName, size: 12) { library.search(tag: meme.kind.kindTag) }
        }
    }

    private func mainColumn(_ meme: Meme, _ geo: GeometryProxy, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: Space.l) {
            mediaStage(meme, geo, wide: wide)
            titleBlock(meme)
            if wide { formatBanner(meme) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $exporting) { ExportSheet(meme: meme) }
    }

    /// The artwork, sized to its medium: pictures centered on the page with the site's shadow; audio a
    /// compact player; text a sheet of paper you can edit in place.
    @ViewBuilder private func mediaStage(_ meme: Meme, _ geo: GeometryProxy, wide: Bool) -> some View {
        switch meme.kind {
        case .tweet:
            // Header, text and date need ~260pt; the media gets the rest of the window.
            TweetThreadView(meme: meme, maxMediaHeight: max(260, geo.size.height - 300))
        case .image, .gif, .video:
            let aspect = max(0.2, library.aspect(for: meme))
            AspectFitBox(aspect: aspect, maxHeight: min(geo.size.height * (wide ? 0.68 : 0.42), 760)) {
                MediaViewer(meme: meme, showing: shownOriginal(meme)).thumbShadow()
            }
        case .audio:
            MediaViewer(meme: meme, showing: shownOriginal(meme)).id(showOriginal)
        case .text, .article:
            TextField("", text: $textVerbatim, axis: .vertical)
                .lineLimit(1...)
                .textFieldStyle(.plain)
                .zfont(17)
                .lineSpacing(4)
                .foregroundStyle(Theme.text)
                .onSubmit { saveFields() }
                .frame(maxWidth: Theme.fieldMaxWidth, alignment: .leading)
                .padding(.horizontal, Space.xl).padding(.vertical, Space.xl)
                .background(Theme.paper)
                .overlay(Rectangle().stroke(Theme.border))
                .thumbShadow()
                .frame(maxWidth: .infinity)
        }
    }

    private func shownOriginal(_ meme: Meme) -> Asset? { showOriginal ? library.formats(of: meme.id).original : nil }

    /// Where the shown file came from, or a warning when it's only in an uncommon format.
    @ViewBuilder private func formatBanner(_ meme: Meme) -> some View {
        let (primary, original) = library.formats(of: meme.id)
        if let p = primary, let source = p.sourceLabel {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 11)).foregroundStyle(Theme.link)
                if showOriginal, let o = original {
                    Text("Showing the original \(o.formatLabel), an uncommon format.").zfont(12).foregroundStyle(Theme.text)
                    Spacer(minLength: Space.s)
                    LinkText(text: "Back to \(p.formatLabel)", size: 12, weight: .bold) { showOriginal = false }
                } else {
                    Text(original != nil ? "Converted from \(source). The original is kept too."
                                         : "Converted from \(source) (the original wasn't kept).").zfont(12).foregroundStyle(Theme.text)
                    Spacer(minLength: Space.s)
                    if original != nil { LinkText(text: "View original", size: 12, weight: .bold) { showOriginal = true } }
                }
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.paper))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.rule))
        } else if let p = primary, p.compatibility(kind: meme.kind) == .uncommon,
                  let target = FormatPolicy.popularTarget(kind: meme.kind, ext: p.ext, codecs: p.codecs) {
            FlowLayout(spacing: Space.m, lineSpacing: Space.s) {
                HStack(spacing: Space.iconLabel) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                    Text("\(p.formatLabel) may not open everywhere.").zfont(12, .bold)
                }.foregroundStyle(Theme.warnInk).frame(minHeight: Space.control)
                if library.canConvert {
                    GlassButton(title: "Convert to \(target.label)", symbol: "arrow.triangle.2.circlepath", prominent: true) {
                        library.convertMeme(meme.id, keepOriginal: keepOriginalOnConvert) {
                            self.meme = library.meme(id) ?? meme
                            tags = library.tags(of: id)
                        }
                    }
                    MBToggle(isOn: $keepOriginalOnConvert, label: "Keep original")
                        .frame(minHeight: Space.control)
                }
            }
            .padding(.horizontal, Space.m).padding(.vertical, Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.warnBackground))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.warnBorder))
        }
    }

    /// Kind tile + Trebuchet title + "in Category" line + date — the deviation title block.
    private func titleBlock(_ meme: Meme) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .top, spacing: Space.m) {
                RoundedRectangle(cornerRadius: 3).fill(Theme.surface)
                    .frame(width: 44, height: 44)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.border))
                    .overlay(Image(systemName: meme.kind.symbol).font(.system(size: 18)).foregroundStyle(Theme.muted))
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(title(meme)).dfont(24).foregroundStyle(Theme.text).lineLimit(2)
                        .shadow(color: .white.opacity(0.65), radius: 0, y: 1)
                        .accessibilityIdentifier("postTitle")
                        .shadow(color: .white.opacity(0.7), radius: 0, x: 0, y: 1)
                    HStack(spacing: Space.xs) {
                        Text("in").foregroundStyle(Theme.text)
                        LinkText(text: meme.kind.categoryName, size: 12) { library.search(tag: meme.kind.kindTag) }
                        Text("· added " + Date(timeIntervalSince1970: Double(meme.createdAt) / 1000).formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(Theme.muted)
                    }
                    .zfont(12)
                }
            }
            Rule()
        }
    }

    private func title(_ meme: Meme) -> String {
        switch meme.kind {
        case .tweet: if case .tweet(let p) = meme.payload { return "\(p.authorName) @\(p.handle)" }
        default: break   // a text post's words are the artwork above; the title names it instead
        }
        let general = tags.filter { $0.kind == .normal }.prefix(4).map(\.name)
        if !general.isEmpty { return general.joined(separator: " ") }
        if let n = library.primaryAsset(of: meme.id)?.originalName { return (n as NSString).deletingPathExtension }
        return meme.kind.categoryName
    }

    private var tagsBlock: some View {
        SectionBlock(title: "Tags") {
            if editingTags {
                LinkText(text: "Cancel", size: 12) { editingTags = false }
                GlassButton(title: "Save tags", prominent: true) { saveTags() }
            } else {
                LinkText(text: "Edit", size: 12, action: editTags)
                    .accessibilityLabel("Edit tags")
            }
        } content: {
            if editingTags {
                TagFields(general: $generalLine, meta: $metaLine, save: saveTags)
            } else if tags.isEmpty {
                Text("No tags yet.").zfont(12).foregroundStyle(Theme.muted)
            } else {
                TagLine(tags: tags.filter { $0.kind == .normal } + tags.filter { $0.kind == .meta }) { tag in
                    library.removeTag(id, tag.name)
                    tags = library.tags(of: id)
                }
            }
        }
    }

    // MARK: Side column

    private func sideColumn(_ meme: Meme, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: Space.l) {
            if wide { moreFrom(meme) }
            tagsBlock
            PostNotes(kind: meme.kind, text: $textExact, verbatim: $textVerbatim, context: $context, save: saveFields)
            if !wide {
                formatBanner(meme)
                moreFrom(meme)
            }
            actions(meme)
            related(meme)
            details(meme)
        }
    }

    /// The big "Add to Favourites"-style button (Share) and a list of icon links under it.
    @ViewBuilder private func actions(_ meme: Meme) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            if let url = meme.kind == .tweet ? library.tweetShareURL(meme) : library.primaryAsset(of: meme.id).flatMap({ library.fileURL($0) }) {
                ShareLink(item: url) {
                    HStack(spacing: Space.s) {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 16, weight: .medium))
                        Text("Share").zfont(12, .bold)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SoftButtonStyle(kind: .prominent)).linkPointer()
            }
            VStack(alignment: .leading, spacing: Space.s) {
                if meme.kind == .tweet {
                    if hasTweetMedia(meme) {
                        let asMedia = library.tweetModel(meme, withQuote: false).mediaOnly
                        actionLink(asMedia ? "Show as tweet" : "Show as media only", asMedia ? "text.bubble" : "photo.on.rectangle") {
                            library.toggleTweetDisplay(meme.id)
                            self.meme = library.meme(id) ?? meme
                        }
                        actionLink("Add media as meme", "square.and.arrow.down.on.square") { _ = library.extractTweetMedia(meme.id) }
                    }
                    actionLink("Export as PNG", "photo") { exportTweetPNG(meme) }
                }
                if meme.payload.composite != nil { actionLink("Edit layout…", "rectangle.split.2x1") { library.compositeEditor = .meme(meme.id) } }
                if MediaEditor.canCrop(meme.kind) || MediaEditor.canTrim(meme.kind), meme.payload.composite == nil {
                    actionLink(StagedDetailView.editTitle(meme.kind, edited: library.primaryAsset(of: meme.id)?.edit != nil),
                               StagedDetailView.editSymbol(meme.kind)) { library.editTarget = .meme(meme.id) }
                }
                if library.formats(of: meme.id).primary != nil { actionLink("Export…", "square.and.arrow.down") { exporting = true } }
                actionLink("Delete", "trash", danger: true) { if library.delete(meme.id) { library.popDetailImmediate() } }
            }
            .padding(.leading, Space.l)   // icons line up with the Share icon inside the button above
        }
    }

    private func actionLink(_ title: String, _ symbol: String, danger: Bool = false, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: Space.s) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(danger ? Theme.danger : Theme.muted).frame(width: 16)
            LinkText(text: title, color: danger ? Theme.danger : Theme.link, size: 12, weight: .bold, action: action)
        }
    }

    /// "More from Posts": the previous / next post as real thumbnails you can read.
    @ViewBuilder private func moreFrom(_ meme: Meme) -> some View {
        let prev = library.neighbor(of: meme.id, -1).flatMap { library.meme($0) }
        let next = library.neighbor(of: meme.id, 1).flatMap { library.meme($0) }
        if prev != nil || next != nil {
            SectionBlock(library.query.isEmpty ? "More from Posts" : "More from this search") {
                HStack(alignment: .top, spacing: Space.l) {
                    neighbor(prev, next: false)
                    neighbor(next, next: true)
                }
            }
        }
    }

    @ViewBuilder private func neighbor(_ m: Meme?, next: Bool) -> some View {
        // Two boxes exactly fill the column: (column − 16 gap) / 2 wide, 4:3.
        let w = ((sideWidth - Space.l) / 2).rounded(.down)
        let box = CGSize(width: w, height: (w * 0.75).rounded())
        VStack(spacing: Space.s) {
            if let m {
                Button { library.openDetailReplacing(m.id) } label: {
                    ThumbCell(meme: m, size: neighborSize(m, box)).frame(width: box.width, height: box.height)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).linkPointer()
                .task(id: m.id) {
                    if m.kind == .video, let asset = library.primaryAsset(of: m.id), let url = library.playableURL(for: asset) {
                        await library.loader.prepareFirstFrame(url, sha: asset.sha256)
                    }
                }
                LinkText(text: next ? "Next ›" : "‹ Previous", size: 12, weight: .bold) { library.openDetailReplacing(m.id) }
                    .accessibilityIdentifier(next ? "postNext" : "postPrevious")
            } else {
                Color.clear.frame(width: box.width, height: box.height)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func neighborSize(_ m: Meme, _ box: CGSize) -> CGSize {
        if let a = library.mediaOnlyAspect(m) {
            return a > box.width / box.height ? CGSize(width: box.width, height: (box.width / a).rounded())
                                              : CGSize(width: (box.height * a).rounded(), height: box.height)
        }
        switch m.kind {
        case .text, .article, .audio, .tweet: return box
        default:
            let a = max(0.2, library.aspect(for: m))
            return a > box.width / box.height ? CGSize(width: box.width, height: (box.width / a).rounded())
                                              : CGSize(width: (box.height * a).rounded(), height: box.height)
        }
    }

    /// "Featured in:" — related posts with their relation.
    @ViewBuilder private func related(_ meme: Meme) -> some View {
        let rels = library.relations(of: meme.id)
        if !rels.isEmpty {
            SectionBlock("Related") {
                ForEach(rels, id: \.to.rawValue) { r in
                    let other = r.from == meme.id ? r.to : r.from
                    if let m = library.meme(other) {
                        Button { library.openDetail(other) } label: {
                            HStack(spacing: Space.m) {
                                ThumbMini(meme: m).thumbShadow()
                                VStack(alignment: .leading, spacing: Space.xs / 2) {
                                    Text(r.from == meme.id ? r.kind.rawValue.capitalized : "\(r.kind.rawValue.capitalized) of this").dfont(15).foregroundStyle(Theme.link)
                                    Text(m.kind.categoryName).zfont(11).foregroundStyle(Theme.muted)
                                }
                            }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).linkPointer()
                    }
                }
            }
        }
    }

    @ViewBuilder private func details(_ meme: Meme) -> some View {
        FileDetails {
            detailRow("Added", Date(timeIntervalSince1970: Double(meme.createdAt) / 1000).formatted(date: .long, time: .shortened))
            if let a = library.primaryAsset(of: meme.id) {
                if let n = a.originalName { detailRow("File", n) }
                detailRow("Format", a.formatLabel + (a.compatibility(kind: meme.kind) == .popular ? " (popular)" : " (uncommon)"))
                if let e = a.edit { detailRow("Edited", StagedDetailView.describe(e, kind: meme.kind)) }
                if let l = meme.payload.composite?.layout {
                    detailRow("Combined", "\(library.assets(of: meme.id).filter { $0.role == .part }.count) pictures, \(l.arrangement.label.lowercased())")
                }
                if let o = library.formats(of: meme.id).original {
                    detailRow("Original", "\(o.formatLabel) · \(ByteCountFormatter.string(fromByteCount: o.bytes, countStyle: .file))")
                }
                if let w = a.width, let h = a.height, w > 0, h > 0 { detailRow("Resolution", "\(w) × \(h)") }
                if let ms = a.durationMs, ms > 0 { detailRow("Duration", Duration.milliseconds(ms).formatted(.time(pattern: .minuteSecond))) }
                detailRow("File size", ByteCountFormatter.string(fromByteCount: a.bytes, countStyle: .file) + " · " + a.ext)
                detailRow("SHA-256", String(a.sha256.prefix(12)) + "…")
            }
            if case .tweet(let p) = meme.payload {
                detailRow("Tweet", p.url)
                if let w = p.waybackURL { detailRow("Wayback", w) }
            }
        }
    }

    private func hasTweetMedia(_ meme: Meme) -> Bool {
        library.assets(of: meme.id).contains { $0.role == .media && MediaType.detect(ext: $0.ext) != nil }
    }

    /// The same picture the Telegram bot sends (drawn by the core, stored as the tweet's render).
    private func exportTweetPNG(_ meme: Meme) {
        #if os(macOS)
        guard let asset = library.tweetRender(meme), let src = library.fileURL(asset) else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "tweet.\(asset.ext)"
        if panel.runModal() == .OK, let url = panel.url { try? FileManager.default.removeItem(at: url); try? FileManager.default.copyItem(at: src, to: url) }
        #endif
    }
}

struct TagFields: View {
    @Environment(\.zoom) private var zoom
    @Binding var general: String
    @Binding var meta: String
    let save: () -> Void

    var body: some View {
        field("General", $general, Theme.general)
        field("Meta", $meta, Theme.meta)
    }

    private func field(_ label: String, _ line: Binding<String>, _ tint: Color) -> some View {
        HStack(spacing: Space.s) {
            Text(label).zfont(12).foregroundStyle(Theme.muted).frame(width: 56 * zoom, alignment: .leading)
            SteadyTextField(text: line, placeholder: "Space-separated tags", size: 13, color: tint, onSubmit: save)
                .accessibilityLabel(label)
                .fieldChrome()
        }
    }
}

struct FileDetails<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Button { expanded.toggle() } label: {
                Label("Details", systemImage: expanded ? "chevron.down" : "chevron.right")
                    .zfont(12, .bold).foregroundStyle(Theme.link)
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).linkPointer()
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("postDetails")
            if expanded {
                Grid(alignment: .leading, horizontalSpacing: Space.m, verticalSpacing: Space.s) { content() }
            }
        }
    }
}

@MainActor func detailRow(_ k: String, _ v: String) -> some View {
    GridRow(alignment: .firstTextBaseline) {
        Text(k).zfont(12).foregroundStyle(Theme.muted)
        Text(v).zfont(12, .bold).foregroundStyle(Theme.text).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .trailing).multilineTextAlignment(.trailing)
    }
}

/// Show saved notes without opening three editors or repeating a text post's body.
struct PostNotes: View {
    let kind: MemeKind
    @Binding var text: String
    @Binding var verbatim: String
    @Binding var context: String
    let save: () -> Bool
    @State private var editing = false

    var body: some View {
        let isText = kind == .text || kind == .article
        if editing {
            SectionBlock(title: "Text & context") {
                GlassButton(title: "Save", prominent: true) {
                    if save() { editing = false }
                }
                .accessibilityIdentifier("savePostNotes")
            } content: {
                Field(title: "Text", text: $text, onCommit: { _ = save() })
                if !isText {
                    Field(title: "Verbatim — as written in the meme", text: $verbatim, onCommit: { _ = save() })
                }
                Field(title: "Context", text: $context, lines: 2, onCommit: { _ = save() })
                    .accessibilityIdentifier("postContext")
            }
        } else if text.isEmpty && (isText || verbatim.isEmpty) && context.isEmpty {
            LinkText(text: isText ? "+ Add context" : "+ Add text or context", size: 12) { editing = true }
        } else {
            SectionBlock(title: "Text & context") {
                LinkText(text: "Edit", size: 12) { editing = true }
                    .accessibilityLabel("Edit text or context")
                    .accessibilityIdentifier("editPostNotes")
            } content: {
                note("Text", text)
                if !isText { note("Verbatim", verbatim) }
                note("Context", context)
            }
        }
    }

    @ViewBuilder private func note(_ name: String, _ value: String) -> some View {
        if !value.isEmpty {
            Text("\(Text(name).bold())  \(value)").zfont(12).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}

struct ThumbMini: View {
    @Environment(Library.self) private var library
    @Environment(\.zoom) private var zoom
    let meme: Meme
    var body: some View {
        Group {
            if meme.kind == .tweet {
                // A tweet this small: its first picture, else its author.
                let m = library.tweetModel(meme, withQuote: false)
                if let url = m.media.first?.url ?? m.avatar {
                    LoadedImage(key: "poster:" + url.path, load: { await $0.loadPoster(url) }) { _ in Theme.surfaceSunk }
                } else { Theme.surfaceSunk.overlay(Image(systemName: "text.bubble").foregroundStyle(Theme.muted)) }
            } else if let img = library.thumbnail(for: meme) { Image(platform: img).resizable().scaledToFill() }
            else { CardPreview(meme: meme) }
        }.frame(width: 56 * zoom, height: 56 * zoom).clipped()
    }
}

/// Kind-specific viewer.
struct MediaViewer: View {
    @Environment(Library.self) private var library
    let meme: Meme
    /// Show this file instead of the primary one (the kept original).
    var showing: Asset? = nil

    var body: some View {
        let asset = showing ?? library.primaryAsset(of: meme.id)
        let url = asset.flatMap { library.fileURL($0) }
        switch meme.kind {
        case .gif:
            if let url { AnimatedGif(url: url) }   // plays in place, like the gallery tile
            else { Text("Cannot load image").foregroundStyle(Theme.muted).frame(height: 200) }
        case .image:
            if let url, let img = library.displayImage(url) {
                Image(platform: img).resizable().scaledToFit()
            } else { Text("Cannot load image").foregroundStyle(Theme.muted).frame(height: 200) }
        case .video:
            if let asset, let playable = library.playableURL(for: asset) {
                MediaPlayer(url: playable, frameKey: asset.sha256).id(playable)
            } else if let asset {
                PreparingPreview(meme: meme, asset: asset)
            } else { Text("Missing video file").foregroundStyle(Theme.muted) }
        case .audio:
            if let url { MediaPlayer(url: url, isAudio: true).id(url) }
            else { Text("Missing audio file").foregroundStyle(Theme.muted) }
        case .text, .article:
            // Card hugs the text (up to a readable width), left-aligned — not a full-width void.
            Text((meme.textVerbatim ?? meme.textExact ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                .zfont(15).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: Theme.fieldMaxWidth, alignment: .leading)
                .padding(Space.l)
                .background(Theme.paper)
                .overlay(Rectangle().stroke(Theme.border))
        case .tweet:
            TweetCard(meme: meme).frame(maxWidth: 600)
        }
    }
}


/// Reply chain (ancestors, oldest first) above the tweet, with buttons to fetch more.
struct TweetThreadView: View {
    static let focalID = "tweet-focal"
    @Environment(Library.self) private var library
    let meme: Meme
    var maxMediaHeight: CGFloat = 460

    var body: some View {
        let _ = library.threadVersion
        let ancestors = library.replyAncestors(of: meme.id)       // nearest first
        let pending = library.threadPending(of: meme.id)
        VStack(alignment: .leading, spacing: 0) {
            if pending.parent {
                HStack(spacing: Space.s) {
                    GlassButton(title: "Load the whole thread", symbol: "arrow.up.to.line") { library.loadReplyChain(of: meme.id) }
                    GlassButton(title: "Previous tweet only", symbol: "arrow.up") { library.loadReplyParent(of: meme.id) }
                }
                .padding(.bottom, Space.m)
            }
            // The thread above, oldest first, each tweet joined to the next by a line from its avatar.
            ForEach(ancestors.reversed(), id: \.id) { a in
                Button { library.openDetail(a.id) } label: {
                    TweetCard(meme: a, maxMediaHeight: 320)
                }.buttonStyle(.plain).linkPointer()
                Rectangle().fill(Theme.border).frame(width: 2, height: Space.l).padding(.leading, Space.l + 21)
            }
            TweetCard(meme: meme, maxMediaHeight: maxMediaHeight).id(Self.focalID)
        }
        .frame(maxWidth: 600, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

/// Stand-in while an uncommon video is turned into a playable preview.
struct PreparingPreview: View {
    @Environment(Library.self) private var library
    let meme: Meme
    let asset: Asset
    var body: some View {
        let failed = library.previewURL(asset).map(library.failedPreviews.contains) ?? false
        ZStack {
            Theme.surfaceSunk
            if failed || !library.canConvert, let img = library.thumbnail(for: meme) { Image(platform: img).resizable().scaledToFit().opacity(0.55) }
            VStack(spacing: Space.s) {
                if failed {
                    Text("Could not prepare this video.").zfont(12, .bold).foregroundStyle(Theme.text)
                    Button("Retry") { library.requestPreview(asset) }
                } else if library.canConvert {
                    MBSpinner(size: 22)
                    Text("Preparing a playable preview of \(asset.formatLabel)…").zfont(12, .bold).foregroundStyle(Theme.text)
                } else {
                    Image(systemName: "film").font(.system(size: 22)).foregroundStyle(Theme.faint)
                    Text("This device can't play \(asset.formatLabel) without the media tools.").zfont(12).foregroundStyle(Theme.text)
                }
            }
            .padding(Space.m)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.paper.opacity(0.9)))
        }
        .task(id: asset.sha256) { library.requestPreview(asset) }
    }
}
