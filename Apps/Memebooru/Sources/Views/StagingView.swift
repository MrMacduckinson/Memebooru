import SwiftUI
import MemebooruCore

/// A batch confirmation describes the exact set the user saw, even if Staging
/// refreshes while the dialog is open.
private struct StagingAction {
    let ids: [String]
    let selected: Bool
    let discard: Bool
    var title: String {
        let count = plural(ids.count, "item")
        if discard { return "Discard \(count)?" }
        return selected ? "Commit \(count)?" : "Check \(count) for duplicates?"
    }

    var message: String {
        if discard { return "Move \(selected ? "the selection" : "the shown items") to the trash. You can restore them from History." }
        let scope = selected ? "Add all selected items to Posts, including possible duplicates."
                             : "Add only the shown items without possible duplicates to Posts."
        return scope + " Undo removes the posts without returning them to Staging."
    }

    @MainActor func apply(to library: Library) {
        let items = selected ? library.selectedStaged : library.shownStaged
        guard ids == items.map(\.id) else {
            library.errorMessage = "The list changed. Review the items and try again."
            return
        }
        if discard {
            if selected { library.discardSelected() } else { library.discardAllStaged() }
        } else {
            if selected { library.commitSelected() } else { library.commitAllClean() }
        }
    }
}

struct StagingView: View {
    @Environment(Library.self) private var library
    @Environment(\.compactLayout) private var compact
    @Environment(\.zoom) private var zoom
    @FocusState private var filterFocused: Bool
    @State private var scroll = ScrollPosition(edge: .top)
    @State private var action: StagingAction?

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                let shown = library.shownStaged
                VStack(alignment: .leading, spacing: Space.l) {
                    header
                    if !library.stagedItems.isEmpty { toolbar }
                    if library.stagingSelecting {
                        SelectionBar { confirm(discard: $0) }
                    }
                    if library.stagedItems.isEmpty {
                        EmptyState(icon: "tray", title: "Nothing pending", subtitle: "Drop files anywhere in the window or use Add in the header.")
                    } else if shown.isEmpty {
                        EmptyState(icon: "magnifyingglass", title: "Nothing matches", subtitle: "Try another search or clear the filters.")
                    } else if library.stagingGrid {
                        GalleryGrid(width: geo.size.width) { box in
                            ForEach(shown, id: \.id) { StagedGalleryCell(item: $0, box: box) }
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: Space.l) {
                            ForEach(shown, id: \.id) { item in
                                StagedRow(item: item, compact: compact || geo.size.width < 840 * zoom)
                            }
                        }
                    }
                }
                .pageInsets()
            }
            .scrollPosition($scroll)
        }
        .pageBackground()
        .disabled(library.busy != nil)
        .alert(action?.title ?? "", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
               presenting: action) { request in
            Button(request.discard ? "Discard" : "Add to Posts", role: request.discard ? .destructive : nil) {
                request.apply(to: library)
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
        .onAppear { library.reloadStaging() }
        #if DEBUG
        .task {
            let speed = UserDefaults.standard.double(forKey: "autoScroll")
            guard speed > 0 else { return }
            try? await Task.sleep(for: .seconds(2))
            for i in 0..<600 { scroll.scrollTo(y: CGFloat(i) * speed / 60); try? await Task.sleep(for: .milliseconds(16)) }
        }
        #endif
    }

    private func confirm(discard: Bool) {
        guard library.finishStagedEditing() else { return }
        let selected = library.stagingSelecting
        let items = selected ? library.selectedStaged : library.shownStaged
        guard !items.isEmpty else { return }
        action = StagingAction(ids: items.map(\.id), selected: selected, discard: discard)
    }

    private var filtered: Bool {
        library.stagingKind != nil || library.stagingFilter.contains { !$0.isWhitespace }
    }

    private var header: some View {
        let total = library.stagedItems.count
        let count = library.shownStaged.count
        let summary = filtered && total > 0 ? "\(count) of \(total)" : "\(total) pending"
        return PageHeader(title: "Staging", subtitle: summary) {
            if total > 0 && !library.stagingSelecting {
                GlassButton(title: "Commit clean…") { confirm(discard: false) }
                .disabled(count == 0)
                .help("Add only the shown items with no possible duplicates.")
                .accessibilityIdentifier("staging.clean")
                GlassButton(title: filtered ? "Discard shown…" : "Discard all…", tint: Theme.danger) { confirm(discard: true) }
                    .disabled(count == 0)
                    .accessibilityIdentifier("staging.discard")
            }
            GlassButton(title: "Add files", symbol: "plus", prominent: true) { library.presentFileImporter = true }
        }
    }

    private var toolbar: some View {
        let counts = library.stagedItems.reduce(into: [MemeKind: Int]()) { $0[$1.kind, default: 0] += 1 }
        return VStack(alignment: .leading, spacing: Space.m) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.m) { filterField.frame(minWidth: 180, maxWidth: 360); Spacer(minLength: 0); layoutControls }
                VStack(alignment: .leading, spacing: Space.s) { filterField; layoutControls }
            }
            if counts.count > 1 || filtered {
                let kind = Binding(get: { library.stagingKind }, set: { if library.finishStagedEditing() { library.stagingKind = $0 } })
                KindTabs(counts: counts, total: library.stagedItems.count, selection: kind)
            }
        }
    }

    private var layoutControls: some View {
        let grid = Binding(get: { library.stagingGrid }, set: { if library.finishStagedEditing() { library.stagingGrid = $0 } })
        return HStack(spacing: Space.m) {
            if library.stagingGrid {
                GlassButton(title: library.stagingSelecting ? "Done" : "Select", symbol: "checkmark.circle") {
                    library.stagingSelecting.toggle()
                }
                .help("Choose several items. On Mac you can also ⌘-click a thumbnail.")
                .accessibilityIdentifier("staging.select")
            }
            LayoutTabs(grid: grid)
        }
        .fixedSize()
    }

    private var filterField: some View {
        let term = Binding(get: { library.stagingFilter }, set: { if library.finishStagedEditing() { library.stagingFilter = $0 } })
        return HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
            TextField("", text: term, prompt: Text("Find in staging").foregroundStyle(Theme.faint))
                .textFieldStyle(.plain).zfont(12).focused($filterFocused)
                .accessibilityLabel("Find in staging").accessibilityIdentifier("stagingFilter")
                .help("Search tags, filenames, text and tweet authors.")
            if !term.wrappedValue.isEmpty {
                Button { term.wrappedValue = ""; filterFocused = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain).linkPointer().accessibilityLabel("Clear search").accessibilityIdentifier("staging.clear")
            }
        }
        .fieldChrome(focused: filterFocused, height: compact ? 36 : 32)
    }
}

private struct SelectionBar: View {
    @Environment(Library.self) private var library
    @Environment(\.archiveLayout) private var layout
    let confirm: (Bool) -> Void
    @State private var addingTags = false
    @State private var tags = ""
    @FocusState private var focused: Bool

    var body: some View {
        let chosen = library.selectedStaged
        let all = !chosen.isEmpty && chosen.count == library.shownStaged.count
        let narrow = layout.width < 450
        let summary = HStack(spacing: Space.m) {
            Text("\(chosen.count) selected").zfont(12, .bold).foregroundStyle(Theme.text)
                .accessibilityIdentifier("selection.count")
            LinkText(text: all ? "Clear" : "Select all", size: 12) {
                if all { library.stagingSelection = [] } else { library.selectShown() }
            }
            .accessibilityIdentifier("selection.all")
            .disabled(library.shownStaged.isEmpty)
        }
        let actions = Group {
            if chosen.count >= 2 && chosen.allSatisfy(Library.combinable) {
                GlassButton(title: "Combine", symbol: narrow ? nil : "rectangle.split.2x1") {
                    library.compositeEditor = .new(chosen.map(\.id))
                }
                .accessibilityIdentifier("selection.combine")
            }
            GlassButton(title: narrow ? "Tags…" : "Add tags", symbol: narrow ? nil : "tag") { addingTags.toggle(); focused = addingTags }
                .accessibilityLabel("Add tags")
                .accessibilityIdentifier("selection.tags")
            GlassButton(title: "Commit", prominent: true) { confirm(false) }
                .accessibilityIdentifier("selection.commit")
            GlassButton(title: "Discard", tint: Theme.danger) { confirm(true) }
                .accessibilityIdentifier("selection.discard")
        }
        .disabled(chosen.isEmpty)

        VStack(alignment: .leading, spacing: Space.m) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s) { summary; Spacer(minLength: Space.m); actions }
                VStack(alignment: .leading, spacing: Space.s) {
                    summary
                    FlowLayout(spacing: Space.s, lineSpacing: Space.s) { actions }
                }
            }
            if addingTags {
                Rule()
                Text("Add general tags to \(plural(chosen.count, "draft")). Existing tags stay in place.")
                    .zfont(12).foregroundStyle(Theme.muted)
                HStack(spacing: Space.s) {
                    TextField("Space-separated tags", text: $tags)
                        .textFieldStyle(.plain).zfont(13).foregroundStyle(Theme.general)
                        .focused($focused).fieldChrome(focused: focused)
                        .autocorrectionDisabled().onSubmit(apply)
                        .accessibilityIdentifier("selection.tagField")
                    GlassButton(title: "Apply", prominent: true, action: apply)
                        .disabled(chosen.isEmpty || !tags.contains { !$0.isWhitespace })
                        .accessibilityIdentifier("selection.apply")
                }
            }
        }
        .padding(Space.m)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius).fill(Theme.paper))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).stroke(Theme.border))
    }

    private func apply() {
        Task { if await library.addTagsToSelection(tags) { addingTags = false; tags = "" } }
    }
}


/// "Grid  List" — how Staging lays out its items.
struct LayoutTabs: View {
    @Binding var grid: Bool
    var body: some View {
        HStack(spacing: Space.xs) {
            tab("Grid", "square.grid.2x2", on: grid) { grid = true }.accessibilityIdentifier("layout.grid")
            tab("List", "list.bullet", on: !grid) { grid = false }.accessibilityIdentifier("layout.list")
        }
    }
    private func tab(_ title: String, _ symbol: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                Image(systemName: symbol).font(.system(size: 11))
                Text(title).zfont(12, on ? .bold : .regular)
            }
        }
        .buttonStyle(SoftButtonStyle(kind: on ? .prominent : .normal)).linkPointer()
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct StagedRow: View {
    @Environment(Library.self) private var library
    @Environment(\.zoom) private var zoom
    let item: StagedItem
    let compact: Bool
    private var expanded: Bool { library.stagingEditor?.id == item.id }
    private var thumbSide: CGFloat { compact ? 88 : (expanded ? 192 : 96) * min(zoom, 1.2) }
    private func toggle() { library.toggleStagedRow(item) }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? Space.m : Space.l) {
            if item.kind == .tweet {
                // A tweet is reviewed as itself: the card (media, quote, the thread above on demand),
                // its tags and buttons beside it.
                let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.m))
                                     : AnyLayout(HStackLayout(alignment: .top, spacing: Space.l))
                layout {
                    StagedTweetPreview(item: item).frame(maxWidth: compact ? .infinity : 480)
                    VStack(alignment: .leading, spacing: Space.s) {
                        FlowLayout(spacing: Space.m, lineSpacing: Space.s) {
                            LinkText(text: expanded ? "Done editing" : "Edit tags and text", color: Theme.link, size: 12, weight: .bold) { toggle() }
                            let model = library.tweetModel(staged: item, withQuote: false)
                            if !model.media.isEmpty {
                                LinkText(text: model.mediaOnly ? "Show as tweet" : "Show as media only", color: Theme.link, size: 12, weight: .bold) {
                                    if let saved = library.saveStagedEditor(item) { library.toggleTweetDisplay(staged: saved) }
                                }
                            }
                        }
                        tags; notes
                    }
                    if !compact { Spacer(minLength: Space.l) }
                    actions
                }
            } else if compact {
                // Phone: thumb + name on top, notes full width, buttons last.
                HStack(alignment: .top, spacing: Space.m) {
                    StagedThumb(item: item, size: thumbSide).onTapGesture(perform: toggle).linkPointer()
                    VStack(alignment: .leading, spacing: Space.xs) { title; tags }
                }
                notes
                actions
            } else {
                HStack(alignment: .top, spacing: Space.l) {
                    StagedThumb(item: item, size: thumbSide).onTapGesture(perform: toggle).linkPointer()
                    VStack(alignment: .leading, spacing: Space.s) { title; tags; notes }
                    Spacer(minLength: Space.l)
                    actions
                }
            }
            if expanded, let editor = library.stagingEditor {
                @Bindable var fields = editor
                VStack(alignment: .leading, spacing: Space.m) {
                    Field(title: "General tags", text: $fields.general, tint: Theme.general, onCommit: { library.saveStagedEditor(item) })
                        .accessibilityIdentifier("row.tags")
                    Field(title: "Meta tags", text: $fields.meta, tint: Theme.meta, onCommit: { library.saveStagedEditor(item) })
                    Field(title: "Text", text: $fields.text, onCommit: { library.saveStagedEditor(item) })
                    Field(title: "Verbatim", text: $fields.verbatim, onCommit: { library.saveStagedEditor(item) })
                    Field(title: "Context", text: $fields.context, lines: 3, onCommit: { library.saveStagedEditor(item) })
                    HStack(spacing: Space.m) {
                        Spacer()
                        if fields.changed {
                            LinkText(text: "Revert", color: Theme.muted, size: 12) { fields.revert() }
                                .accessibilityIdentifier("row.revert")
                        }
                        GlassButton(title: "Save", prominent: true) { toggle() }.accessibilityIdentifier("row.save")
                    }.frame(maxWidth: Theme.fieldMaxWidth)
                }
                .padding(.leading, compact || item.kind == .tweet ? 0 : thumbSide + Space.l)   // editor lines up with the text column
            }
        }
        .card()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("stagedRow")
    }

    @ViewBuilder private var title: some View {
        let name = item.kind == .text || item.kind == .article ? item.reviewTitle : item.originalName ?? item.reviewTitle
        Button(action: toggle) {
            Text(name).zfont(13, .bold).foregroundStyle(Theme.link).lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(.plain).linkPointer().help(name)
        .accessibilityIdentifier("row.edit")
        Text("\(item.kind.categoryName) · from \(item.source)").zfont(11).foregroundStyle(Theme.muted)
            .lineLimit(1).truncationMode(.middle)
    }

    private var tags: some View {
        FlowLayout(spacing: Space.m) {
            ForEach(item.userTags, id: \.self) { Text($0).zfont(12).foregroundStyle(Theme.general).tagChip() }
            ForEach(item.suggestedTags, id: \.self) { Text($0).zfont(12).foregroundStyle(Theme.meta).tagChip() }
        }
    }

    /// Format caution and possible duplicates.
    @ViewBuilder private var notes: some View {
        if item.compatibility == .uncommon { StagedFormatChoice(item: item).padding(.top, compact ? 0 : Space.xs) }
        let dups = library.duplicates(of: item)
        if !dups.isEmpty {
            FlowLayout(spacing: Space.s) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.danger)
                Text("\(dups.count) possible duplicate\(dups.count == 1 ? "" : "s")").zfont(12, .bold).foregroundStyle(Theme.danger)
                ForEach(Array(dups.enumerated()), id: \.offset) { _, h in
                    if let id = h.memeID, let m = library.meme(id) {
                        Button { library.openDetail(id) } label: { ThumbMini(meme: m).thumbShadow() }.buttonStyle(.plain).linkPointer()
                    }
                }
            }
            .padding(.top, compact ? 0 : Space.xs)
        }
    }

    private var actions: some View {
        HStack(spacing: Space.s) {
            GlassButton(title: item.willConvert && library.canConvert ? "Convert & commit" : "Commit", prominent: true) {
                if let saved = library.saveStagedEditor(item) { library.commit(saved) }
            }
            .accessibilityIdentifier("row.commit")
            GlassIconButton(symbol: "trash", tint: Theme.danger) { library.discard(item) }
                .accessibilityLabel("Discard").accessibilityIdentifier("row.discard")
        }
    }
}

struct StagedThumb: View {
    @Environment(Library.self) private var library
    let item: StagedItem
    var size: CGFloat = 96
    var body: some View {
        Group {
            if [.image, .gif, .video].contains(item.kind) {
                // Any picture or video format: a real frame (made on the media pool, ffmpeg for what the OS can't read).
                LoadedImage(key: "staged:" + item.sha256, fit: .fit, load: { await $0.loadStagedThumbnail(item) }) { failed in
                    LitCard(label: item.kind.rawValue.uppercased()) {
                        Group {
                            if failed { Image(systemName: item.kind.symbol).font(.system(size: 22)).foregroundStyle(Theme.faint) }
                            else { MBSpinner() }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .thumbShadow()
                .overlay(alignment: .bottomLeading) {
                    if item.kind == .video {
                        Image(systemName: "play.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(5).background(Theme.menu.opacity(0.75), in: Circle()).padding(Space.xs)
                    }
                }
            } else if item.kind == .text || item.kind == .tweet {
                LitCard(label: "TEXT") {
                    Text(item.textVerbatim ?? "").zfont(11).foregroundStyle(Color(hex: 0x222222))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(Space.s)
                }.thumbShadow()
            } else {
                LitCard(label: item.kind.rawValue.uppercased()) {
                    Image(systemName: item.kind.symbol).font(.system(size: 22)).foregroundStyle(Theme.faint)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }.thumbShadow()
            }
        }
        .frame(width: size, height: size)
    }
}

/// Caution note on a staged file in an uncommon format: what it is, and the two choices for commit.
struct StagedFormatChoice: View {
    @Environment(Library.self) private var library
    let item: StagedItem

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            let icon = Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Theme.warnInk)
            let format = Text("Uncommon format: \(item.formatLabel)").zfont(12, .bold).foregroundStyle(Theme.warnInk)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Space.iconLabel) {
                    icon; format
                    Text("— Telegram, phones and browsers may not open it.").zfont(12).foregroundStyle(Theme.muted)
                }
                // Narrow: the explanation wraps under the format name.
                HStack(alignment: .firstTextBaseline, spacing: Space.iconLabel) {
                    icon
                    VStack(alignment: .leading, spacing: Space.xs) {
                        format
                        Text("Telegram, phones and browsers may not open it.").zfont(12).foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if library.canConvert, let target = item.popularTarget {
                MBToggle(isOn: Binding(get: { item.willConvert }, set: { v in var i = item; i.convert = v; library.updateStaged(i) }),
                         label: "Convert to \(target.label) when adding")
                MBToggle(isOn: Binding(get: { item.willKeepOriginal }, set: { v in var i = item; i.keepOriginal = v; library.updateStaged(i) }),
                         label: "Also keep the original \(item.formatLabel)")
                    .disabled(!item.willConvert)
                    .opacity(item.willConvert ? 1 : 0.45)
            } else {
                Text("Converting needs the media tools (ffmpeg); it will be added as it is.").zfont(12).foregroundStyle(Theme.muted)
            }
        }
        .padding(Space.m)
        .frame(maxWidth: Theme.fieldMaxWidth, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.warnBackground))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.warnBorder))
    }
}

/// A staged tweet as it will be saved: the card, and the thread it replies to (fetched with it) on demand.
struct StagedTweetPreview: View {
    @Environment(Library.self) private var library
    let item: StagedItem
    @State private var showThread = false

    var body: some View {
        let chain = library.stagedChain(item)
        let ancestors = library.stagedAncestors(of: item, chain: chain)
        VStack(alignment: .leading, spacing: 0) {
            if !ancestors.isEmpty {
                if showThread {
                    ForEach(ancestors.reversed(), id: \.id) { a in
                        TweetCardView(model: library.tweetModel(staged: a, chain: chain), maxMediaHeight: 200)
                        Rectangle().fill(Theme.border).frame(width: 2, height: Space.m).padding(.leading, Space.l + 21)
                    }
                } else {
                    LinkText(text: "Show the \(ancestors.count == 1 ? "tweet" : "\(ancestors.count) tweets") it replies to", color: Theme.link, size: 12) {
                        showThread = true
                    }
                    .padding(.bottom, Space.s)
                }
            }
            TweetCardView(model: library.tweetModel(staged: item, chain: chain), maxMediaHeight: 280)
        }
    }
}

/// "All · Tweets · Pictures" — the site's text tabs: the current one dark and bold.
struct KindTabs: View {
    let counts: [MemeKind: Int]
    let total: Int
    @Binding var selection: MemeKind?

    var body: some View {
        FlowLayout(spacing: Space.l) {
            tab(nil, "All", total)
            ForEach(MemeKind.allCases.filter { counts[$0] != nil || $0 == selection }, id: \.self) { k in tab(k, k.categoryName, counts[k] ?? 0) }
        }
    }

    private func tab(_ k: MemeKind?, _ title: String, _ n: Int) -> some View {
        let on = selection == k
        return Button { selection = k } label: {
            HStack(spacing: Space.xs) {
                Text(title).zfont(13, on ? .bold : .regular).foregroundStyle(on ? Theme.text : Theme.link)
                Text("\(n)").zfont(11).foregroundStyle(Theme.muted)
            }
        }
        .buttonStyle(.plain).linkPointer()
        .accessibilityIdentifier("kindTab.\(k?.rawValue ?? "all")")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
