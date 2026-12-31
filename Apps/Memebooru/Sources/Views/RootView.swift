import SwiftUI
import MemebooruCore
import UniformTypeIdentifiers

/// deviantART-2011 shell: dark green header across the top, "Browse / Category" column on the left,
/// the page on the right. Detail pages open over the right side only, so the browse column stays put.
struct RootView: View {
    @Environment(Library.self) private var library
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var drawerOpen = false

    var body: some View {
        @Bindable var lib = library
        GeometryReader { window in
            let layout = ArchiveLayout(width: window.size.width)
            let edge = max(0, (layout.width - 1920) / 2)
            VStack(spacing: 0) {
                Header(availableHeight: window.size.height) { withAnimation(.easeOut(duration: 0.2)) { drawerOpen.toggle() } }
                    .zIndex(3)
                if let b = library.busy { ProgressBar(label: b).zIndex(2) }
                if let label = library.lastUndoLabel { UndoBar(label: label).zIndex(2) }
                if let notice = library.notice { NoticeBar(text: notice).zIndex(2) }
                HStack(spacing: 0) {
                    if !layout.drawer { BrowseSidebar() }
                    DetailNavigator { page }
                }
                .padding(.horizontal, edge)
                .background(alignment: .leading) { Theme.sidebar.frame(width: edge) }
                .overlay(alignment: .leading) { if layout.drawer { drawer } }
            }
            .sheet(item: $lib.compositeEditor) { target in CompositeEditor(target: target).environment(library) }
            .sheet(item: $lib.editTarget) { target in EditSheet(target: target).environment(library) }
            .environment(\.archiveLayout, layout)
            .onChange(of: layout.drawer) { drawerOpen = false }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        .onDisappear {
            // The shared library keeps the editor alive. Reopen on error so its input stays accessible.
            if !library.savePendingChanges() { openWindow(id: "library") }
        }
        .ignoresSafeArea(.container, edges: .top)   // the header IS the title bar (traffic lights sit in it)
        #endif
        .onAppear { if UserDefaults.standard.bool(forKey: "openDrawer") { drawerOpen = true } }   // debug: -openDrawer YES
        .onChange(of: library.section) { drawerOpen = false }
        .onChange(of: library.query) { drawerOpen = false }
        .pageBackground()
        .foregroundStyle(Theme.text)
        .zfont(14)
        .environment(\.zoom, library.zoom)
        .preferredColorScheme(.light)
        .tint(Theme.link)
        .focusEffectDisabled()   // no native blue focus rings — fields draw their own
        .background(TrafficLightAligner(centerY: Theme.headerHeight / 2))
        .fileImporter(isPresented: $lib.presentFileImporter, allowedContentTypes: [.image, .movie, .audio, .plainText, .folder], allowsMultipleSelection: true) { r in
            if let urls = library.pickerSelection(r) { library.stage(urls: urls) }
        }
        .fileImporter(isPresented: $lib.presentCollectionPicker, allowedContentTypes: [.folder]) { r in
            if let url = library.pickerSelection(r) { library.open(url) }
        }
        .alert("Error", isPresented: Binding(get: { library.errorMessage != nil }, set: { if !$0 { library.errorMessage = nil } })) {
            Button("OK") {}
        } message: { Text(library.errorMessage ?? "") }
        .dropDestination(for: URL.self) { urls, _ in library.stage(urls: urls) }
        // Its own view: two file importers on one view don't both work.
        .background {
            Color.clear.fileImporter(isPresented: $lib.presentCombineImporter, allowedContentTypes: [.image], allowsMultipleSelection: true) { r in
                if let urls = library.pickerSelection(r) { library.combineFiles(urls) }
            }
        }

        .sheet(isPresented: $lib.presentXLogin) {
            XLoginView { session in library.setXSession(session) }
        }
        #if os(iOS)
        .sheet(item: $lib.sharedExport) { file in ActivityView(file: file) }
        #endif
    }

    /// Browse column sliding over the page from the left; tapping the dimmed page closes it.
    @ViewBuilder private var drawer: some View {
        if drawerOpen {
            ZStack(alignment: .leading) {
                Color(hex: 0x1D2B20).opacity(0.48).contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { drawerOpen = false } }
                    .transition(.opacity)
                BrowseSidebar().compositingGroup().shadow(color: .black.opacity(0.25), radius: 8, x: 2)
                    .transition(.move(edge: .leading))
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }

    @ViewBuilder private var page: some View {
        switch library.section {
        case .gallery: GalleryView()
        case .staging: StagingView()
        case .duplicates: DuplicatesView()
        case .tags: TagsView()
        case .sync: SyncView()
        case .history: UndoHistoryView()
        }
    }
}

// MARK: - Header ("overhead")

struct Header: View {
    @Environment(Library.self) private var library
    @Environment(\.archiveLayout) private var layout
    let availableHeight: CGFloat
    let onMenu: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: layout.compact ? Space.xs : layout.drawer ? Space.m : layout.gutter) {
                if layout.drawer {
                    Button(action: onMenu) {
                        Image(systemName: "line.3.horizontal").font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Theme.headerText).frame(width: 32, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Toggle sidebar")
                }
                brand
                if !layout.compact {
                    SearchBox(availableHeight: availableHeight).frame(width: layout.searchWidth).zIndex(2)
                }
                Spacer(minLength: 0)
                if !layout.drawer {
                    if let b = library.busy {
                        HStack(spacing: Space.s) {
                            MBSpinner(color: Theme.headerAccent)
                            Text(b).zfont(12).foregroundStyle(Theme.headerMuted).lineLimit(1)
                        }
                    }
                    if library.waybackPending > 0 { WaybackStatus() }
                }
                AddMenu(availableHeight: availableHeight).zIndex(1)
                HeaderLink(title: library.name, image: "PixelCollection", prominent: true, iconOnly: layout.compact) {
                    library.presentCollectionPicker = true
                }
                .frame(maxWidth: layout.drawer ? 100 : 156)
                .fixedSize(horizontal: true, vertical: false)
                .help("Current collection — click to open another")
            }
            #if os(macOS)
            .padding(.leading, 84)  // Room for the three window controls.
            #else
            .padding(.leading, layout.drawer ? Space.xs : Space.l)
            #endif
            .padding(.trailing, layout.gutter)
            .frame(height: Theme.headerHeight)
            .zIndex(1)
            if layout.compact {
                SearchBox(availableHeight: availableHeight).padding(.horizontal, layout.gutter).padding(.bottom, Space.s)
            }
        }
        .frame(maxWidth: 1920)
        .frame(maxWidth: .infinity)
        .background(LinearGradient(colors: [Theme.headerTop, Theme.headerBottom], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) { Theme.headerLine.frame(height: 1); Theme.ruleLight.frame(height: 1) }
                .offset(y: 1).allowsHitTesting(false)
        }
        #if os(macOS)
        .gesture(WindowDragGesture())
        #endif
    }

    private var brand: some View {
        Button { library.go(.gallery) } label: {
            HStack(spacing: layout.drawer ? Space.xs : Space.s) {
                let side: CGFloat = layout.width <= 370 ? 24 : layout.drawer ? 28 : 32
                Image("MemebooruMark").resizable().frame(width: side, height: side)
                    .accessibilityHidden(true)
                Text("Memebooru").font(.custom(Theme.displayFamily, fixedSize: layout.drawer ? 20 : 24).bold())
                    .foregroundStyle(.white).shadow(color: Theme.headerLine, radius: 0.5, y: 1)
                if layout.width > 980 {
                    Text("COLLECTION").font(.custom(Theme.bodyFamily, fixedSize: 10)).kerning(1)
                        .foregroundStyle(Theme.headerText).padding([.top, .leading], Space.xs)
                }
            }.fixedSize()
        }
        .buttonStyle(.plain).linkPointer()
        .padding(.trailing, layout.width > 1210 ? Space.s : 0)
        .accessibilityLabel("Memebooru")
    }
}

/// "Wayback: 3 tweets queued" — saved tweets waiting to be copied to web.archive.org (so they outlive
/// deletion on x.com). Says when it's paused or archive.org is turning requests away; a click pauses / resumes.
struct WaybackStatus: View {
    @Environment(Library.self) private var library
    @State private var hover = false

    var body: some View {
        let n = library.waybackPending
        let tweets = n == 1 ? "1 tweet" : "\(n) tweets"
        let label: String = {
            if !library.waybackEnabled { return "Wayback paused: \(tweets) waiting" }
            if let at = library.waybackRetryAt { return "Wayback busy: \(tweets), retry at \(at.formatted(date: .omitted, time: .shortened))" }
            return "Saving \(tweets) to Wayback"
        }()
        Button { library.setWayback(enabled: !library.waybackEnabled) } label: {
            Text(label).zfont(12).foregroundStyle(hover ? Theme.headerText : Theme.headerMuted).underline(hover).lineLimit(1)
        }
        .buttonStyle(.plain).linkPointer()
        .onHover { hover = $0 }
        .help(library.waybackEnabled
              ? "Saved tweets are copied to the Wayback Machine (web.archive.org) in the background, so they survive deletion on x.com. Click to pause."
              : "Copying saved tweets to the Wayback Machine is paused. Click to resume.")
    }
}

struct HeaderLink: View {
    let title: String
    let image: String
    var prominent = false
    var iconOnly = false
    var active = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                Image(image).resizable().interpolation(.none).frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                if !iconOnly {
                    Text(title).zfont(12, prominent ? .bold : .regular).lineLimit(1)
                        .underline(hover || active)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
            }
            .foregroundStyle(hover || active ? Theme.headerHover : Theme.headerText)
            .shadow(color: Theme.headerLine, radius: 0.5, y: 1)
            .frame(minWidth: 32, minHeight: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).linkPointer()
        .accessibilityLabel(title)
        .onHover { hover = $0 }
    }
}

/// Dark menu panel that hangs off the header (the site's `.oh-menu`).
struct HeaderMenuPanel<Content: View>: View {
    var width: CGFloat? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.vertical, Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.menu)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 4, bottomTrailingRadius: 4))
            .shadow(color: .black.opacity(0.35), radius: 6, x: 0, y: 3)
    }
}

/// A row in a dark header menu: pale text, teal gradient highlight on hover (`.mi:hover`).
struct HeaderMenuRow: View {
    let title: String
    var symbol: String? = nil
    var danger = false
    var trailing: String? = nil
    var highlighted = false
    var wraps = false
    var height = Space.control
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                if let symbol { Image(systemName: symbol).font(.system(size: 12)).frame(width: 16) }
                Text(title).zfont(12).lineLimit(wraps ? nil : 1)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: wraps)
                    .padding(.vertical, wraps ? Space.xs : 0)
                Spacer(minLength: Space.s)
                if let trailing { Text(trailing).zfont(11).foregroundStyle(Theme.headerMuted) }
            }
            .foregroundStyle(hover || highlighted ? .white : (danger ? Color(hex: 0xF0A08F) : Theme.headerText))
            .padding(.horizontal, Space.m).frame(minHeight: height)
            .background(hover || highlighted ? LinearGradient(colors: [Color(hex: 0x518FA1), Color(hex: 0x39798D)], startPoint: .top, endPoint: .bottom) : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).linkPointer()
        .onHover { hover = $0 }
    }
}

struct HeaderMenuSeparator: View {
    var body: some View { Theme.headerLine.frame(height: 1).padding(.vertical, Space.xs) }
}

// MARK: - Left browse column

struct BrowseSidebar: View {
    @Environment(Library.self) private var library
    @Environment(\.archiveLayout) private var layout
    @State private var tagFilter = ""
    @State private var expanded = false
    @FocusState private var filtering: Bool

    /// Kind meta-tags, shown like the site's category list.
    private static let kindTags: [(tag: String, title: String)] = [
        ("picture", "Pictures"), ("gif", "GIFs"), ("video", "Videos"), ("audio", "Audio"),
        ("text", "Text"), ("article", "Articles"), ("tweet", "Tweets"),
    ]

    var body: some View {
        let usage = Dictionary(library.tags.map { ($0.tag.name, $0.usage) }, uniquingKeysWith: { a, _ in a })
        let popular = library.tags.filter { $0.tag.kind == .normal && $0.usage > 0 }
            .sorted { $0.usage == $1.usage ? $0.tag.name < $1.tag.name : $0.usage > $1.usage }
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                group("Browse") {
                    NavRow(title: "Posts", image: "PixelPosts", section: .gallery, count: library.memeCount)
                    NavRow(title: "Staging", image: "PixelStaging", section: .staging, count: library.stagedItems.count)
                    NavRow(title: "Duplicates", image: "PixelDuplicates", section: .duplicates, count: library.duplicateClusters.count)
                    NavRow(title: "History", image: "PixelHistory", section: .history, count: nil)
                }
                group("Manage") {
                    NavRow(title: "Tags", image: "PixelTags", section: .tags, count: nil)
                    NavRow(title: "Sync", image: "PixelSync", section: .sync, count: library.sync.nearby.count)
                }
                let kinds = Self.kindTags.filter { (usage[$0.tag] ?? 0) > 0 }
                if !kinds.isEmpty {
                    group("Category") {
                        ForEach(kinds, id: \.tag) { k in CategoryRow(title: k.title, tag: k.tag, count: usage[k.tag] ?? 0) }
                    }
                }
                if !popular.isEmpty { tagList(popular) }
                Rule()
                SidebarCollectionLink()
            }
            .padding(.horizontal, Space.l)
            .padding(.top, Space.l)
            .padding(.bottom, Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: layout.sidebar)
        .background(Theme.sidebar)
        .overlay(alignment: .trailing) {
            HStack(spacing: 0) { Theme.rule.frame(width: 1); Theme.headerText.frame(width: 1) }
                .offset(x: 1).allowsHitTesting(false)
        }
        .onChange(of: library.collection?.url) { tagFilter = ""; expanded = false }
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ rows: () -> C) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionLabel(text: title)
            VStack(alignment: .leading, spacing: 0) { rows() }
        }
    }

    private func tagList(_ popular: [TagIndexEntry]) -> some View {
        let term = tagFilter.trimmingCharacters(in: .whitespaces)
        let matches = term.isEmpty ? popular : popular.filter { $0.tag.name.localizedCaseInsensitiveContains(term) }
        let visible = term.isEmpty && !expanded ? matches.prefix(14) : matches[...]
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                SectionLabel(text: "Popular tags")
                Text(String(popular.count)).zfont(10).foregroundStyle(Theme.muted)
            }
            TextField("", text: $tagFilter, prompt: Text("Find a tag…").foregroundStyle(Theme.faint))
                .focusedValue(\.editingText, true)
                .textFieldStyle(.plain).zfont(12).focused($filtering)
                .accessibilityLabel("Find a tag").accessibilityIdentifier("sidebarTagFilter")
                .fieldChrome(focused: filtering, height: layout.drawer ? 36 : 28, fill: Theme.paper)
                .padding(.bottom, Space.xs)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(visible) { r in CategoryRow(title: r.tag.name, tag: r.tag.name, count: r.usage) }
                if matches.isEmpty { Text("No matching tags").zfont(12).foregroundStyle(Theme.muted) }
            }
            if term.isEmpty && popular.count > 14 {
                LinkText(text: expanded ? "Show less  ‹" : "All tags  ›", size: 12, weight: .bold) {
                    expanded.toggle()
                }.padding(.leading, Space.l).frame(minHeight: 24)
            }
        }
    }
}

private struct SidebarCollectionLink: View {
    @Environment(Library.self) private var library
    var body: some View {
        Button { library.presentCollectionPicker = true } label: {
            HStack(spacing: Space.s) {
                Image("PixelCollection").resizable().interpolation(.none).frame(width: 16, height: 16)
                Text(library.name).zfont(12).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.system(size: 10))
            }
            .foregroundStyle(Theme.link)
        }
        .buttonStyle(.plain).linkPointer().help("Open another collection")
    }
}

/// The current section stays highlighted while viewing a post.
struct NavRow: View {
    @Environment(Library.self) private var library
    @Environment(\.archiveLayout) private var layout
    let title: String
    let image: String
    let section: Library.Section
    let count: Int?
    @State private var hover = false

    var body: some View {
        let selected = library.section == section
        Button { library.go(section) } label: {
            HStack(spacing: Space.s) {
                Image(image).resizable().interpolation(.none).frame(width: 16, height: 16).accessibilityHidden(true)
                Text(title).zfont(14, selected ? .bold : .regular).lineLimit(1).minimumScaleFactor(0.75)
                    .foregroundStyle(selected ? Theme.selected : (hover ? Theme.linkHover : Theme.link))
                    .shadow(color: selected ? .white : .clear, radius: 0, y: 1)
                    .underline(hover && !selected)
                Spacer(minLength: Space.xs)
                if let count, count > 0 {
                    Text(String(count)).zfont(10).monospacedDigit().foregroundStyle(Theme.muted)
                }
            }
            .padding(.horizontal, Space.xs)
            .frame(minHeight: layout.drawer ? 36 : 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).linkPointer()
        .onHover { hover = $0 }
        .accessibilityIdentifier("nav.\(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Indented category link (a tag search), bold when it is the current query.
struct CategoryRow: View {
    @Environment(\.archiveLayout) private var layout
    @Environment(Library.self) private var library
    let title: String
    let tag: String
    let count: Int
    @State private var hover = false
    var body: some View {
        let current = library.query.trimmingCharacters(in: .whitespaces) == tag && library.section == .gallery
        Button { library.search(tag: tag) } label: {
            HStack(spacing: Space.xs) {
                Text(title).zfont(layout.drawer ? 14 : 12, current ? .bold : .regular).lineLimit(1)
                    .foregroundStyle(current ? Theme.text : (hover ? Theme.linkHover : Theme.link))
                    .underline(hover || current)
                Spacer(minLength: Space.xs)
                Text("\(count)").zfont(10).monospacedDigit().foregroundStyle(Theme.muted)
            }
            .padding(.leading, layout.width <= 1210 ? Space.m : Space.l).padding(.trailing, Space.xs)
            .frame(minHeight: layout.drawer ? 36 : 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).linkPointer()
        .onHover { hover = $0 }
        .accessibilityIdentifier("sidebarTag." + tag)
    }
}

// MARK: - Status strips

/// Progress strip shown during imports / long tasks.
struct ProgressBar: View {
    @Environment(Library.self) private var library
    let label: String
    var body: some View {
        HStack(spacing: Space.m) {
            MBSpinner()
            Text(label).zfont(12, .bold)
            Spacer()
            if library.busyCancellable {
                GlassButton(title: "Stop", tint: Theme.danger) { library.cancelActiveImport() }
            }
        }
        .padding(.horizontal, Space.l).padding(.vertical, Space.s)
        .background(Color(hex: 0xEEF3C8))
        .overlay(alignment: .bottom) { Theme.goBorder.frame(height: 1) }
    }
}

/// Strip with a one-off piece of information (and where to go about it).
struct NoticeBar: View {
    @Environment(Library.self) private var library
    let text: String
    var body: some View {
        HStack(spacing: Space.m) {
            Image(systemName: "info.circle.fill").foregroundStyle(Theme.link)
            Text(text).zfont(12).foregroundStyle(Theme.text)
            Spacer()
            if let target = library.noticeAction {
                GlassButton(title: "Review") { library.go(target); library.notice = nil }
            }
            Button { library.notice = nil } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.muted) }
                .buttonStyle(.plain).linkPointer()
        }
        .padding(.horizontal, Space.l).padding(.vertical, Space.s)
        .background(Theme.surfaceSunk)
        .overlay(alignment: .bottom) { Theme.rule.frame(height: 1) }
    }
}

/// Strip with the last undoable action.
struct UndoBar: View {
    @Environment(Library.self) private var library
    let label: String
    var body: some View {
        HStack(spacing: Space.m) {
            Button { library.go(.history) } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "arrow.uturn.backward.circle").foregroundStyle(Theme.muted)
                    Text(label).zfont(12).foregroundStyle(Theme.text).accessibilityIdentifier("undoLabel")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).linkPointer().help("Open history to review and restore items")
            Spacer()
            GlassButton(title: "Undo") { library.undoLast() }.accessibilityIdentifier("undoButton")
                .disabled(!library.canUndo)
            Button { library.dismissUndo() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.muted) }
                .buttonStyle(.plain).linkPointer()
                .accessibilityLabel("Dismiss undo")
        }
        .padding(.horizontal, Space.l).padding(.vertical, Space.s)
        .background(Theme.surfaceSunk)
        .overlay(alignment: .bottom) { Theme.rule.frame(height: 1) }
    }
}

// MARK: - Add menu

/// "Add ⌄" header menu — a dark dropdown, no native `Menu`.
struct AddMenu: View {
    @Environment(Library.self) private var library
    @Environment(\.archiveLayout) private var layout
    @FocusedValue(\.editingText) private var editingText
    let availableHeight: CGFloat
    @State private var open = false
    @State private var showTweet = false
    @State private var showText = false
    @State private var deletion: Library.TweetDeletion?

    // On compact screens the search field occupies a second header row.
    private var searchHeight: CGFloat { layout.compact ? Space.control + Space.s : 0 }

    var body: some View {
        HeaderLink(title: "Add", image: "PixelAdd", active: open) { open.toggle() }
            .help("Add memes")
            #if os(iOS)
            .onChange(of: open) {
                if open {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
            #endif
            .onChange(of: editingText) { if editingText == true { open = false } }
            .overlay(alignment: .topTrailing) {
                if open { dropdown.offset(y: 40 + searchHeight).zIndex(100) }
            }
            .sheet(isPresented: $showTweet) {
                PromptSheet(title: "Tweet URL", placeholder: "https://x.com/user/status/…") { try await library.importTweet($0) }
            }
            .sheet(isPresented: $showText) {
                PromptSheet(title: "Text meme", placeholder: "Paste text…", multiline: true) { try library.stage(text: $0) }
            }
            .alert("Delete \(plural(deletion?.count ?? 0, "tweet")) from Posts?",
                   isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                   presenting: deletion) { request in
                Button("Delete", role: .destructive) { library.deleteTweets(request) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This affects the whole collection, even when searching. Drafts and hidden thread context stay. You can restore the posts from History.")
            }
    }

    private var dropdown: some View {
        let width = min(250 * max(1, library.zoom), max(1, layout.width - 2 * layout.gutter - 36))
        let height = max(44, availableHeight - Theme.headerHeight - searchHeight - Space.l)
        return HeaderMenuPanel(width: width) {
            ViewThatFits(in: .vertical) {
                options
                ScrollView { options }.frame(height: height)
            }
            .frame(maxHeight: height)
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Files or folder…", "folder", trailing: layout.compact ? nil : "⌘O") { library.presentFileImporter = true }
            row("Combined picture…", "rectangle.split.2x1") { library.presentCombineImporter = true }
            row("Tweet by URL…", "bird") { showTweet = true }
            row("Text…", "text.alignleft") { showText = true }
            HeaderMenuSeparator()
            if library.xLoggedIn {
                row("Import x.com likes", "heart") { library.importLikes() }
                row("Import x.com bookmarks", "bookmark") { library.importBookmarks() }
                row("Log out of x.com", "rectangle.portrait.and.arrow.right") { library.logoutX() }
            } else {
                row("Log in to x.com…", "person.crop.circle") { library.presentXLogin = true }
            }
            HeaderMenuSeparator()
            row(library.waybackEnabled ? "Pause Wayback archiving" : "Resume Wayback archiving",
                library.waybackEnabled ? "pause.circle" : "play.circle") { library.setWayback(enabled: !library.waybackEnabled) }
            row("Delete all tweets…", "trash", danger: true) { deletion = library.reviewTweetDeletion() }
                .disabled(!library.canUndo)
        }
    }

    private func row(_ title: String, _ symbol: String, danger: Bool = false, trailing: String? = nil, _ action: @escaping () -> Void) -> some View {
        HeaderMenuRow(title: title, symbol: symbol, danger: danger, trailing: trailing, wraps: true,
                      height: layout.compact ? 44 : Space.control) { open = false; action() }
    }
}

// MARK: - Search

/// The header search pill: sunken field + "Search" button, tag suggestions in a dark dropdown.
struct SearchBox: View {
    let availableHeight: CGFloat
    @State private var selection: TextSelection?
    @State private var highlighted: String?

    @Environment(Library.self) private var library
    @Environment(\.archiveLayout) private var layout
    @Environment(\.zoom) private var zoom
    @FocusState private var focused: Bool
    @State private var hover = false

    var body: some View {
        @Bindable var lib = library
        let border = RoundedRectangle(cornerRadius: Theme.cardRadius)
        let choices = suggestions
        let shortPrompt = (layout.compact ? layout.width - 2 * layout.gutter : layout.searchWidth) < 225 * zoom
        HStack(spacing: 0) {
            TextField("", text: $lib.typedQuery, selection: $selection, prompt: Text(shortPrompt ? "Tags" : "tags, \"text\", -exclude").foregroundStyle(Color(hex: 0x374B40)))
                .focusedValue(\.editingText, true)
                .textFieldStyle(.plain).zfont(layout.compact ? 14 : 12).foregroundStyle(Color(hex: 0x263D33)).focused($focused)
                .accessibilityLabel("Search posts").accessibilityIdentifier("searchField")
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                #endif
                .onKeyPress(.downArrow) { move(1, in: choices) }
                .onKeyPress(.upArrow) { move(-1, in: choices) }
                .onKeyPress(.return) {
                    guard let choice = choices.first(where: { $0.text == highlighted }) else { return .ignored }
                    complete(choice)
                    return .handled
                }
                .onKeyPress(.escape) { focused = false; return .handled }
                .onSubmit { if library.submitSearch() { focused = false } }
                .onChange(of: selection) { highlighted = nil }
                .onChange(of: library.query) { highlighted = nil }
                .onChange(of: focused) { highlighted = nil }
                .onChange(of: library.section) { if library.section != .gallery { focused = false } }
                .onChange(of: library.detailStack.isEmpty) { if !library.detailStack.isEmpty { focused = false } }
                .onChange(of: library.wantSearchFocus, initial: true) { _, v in if v { focused = true; library.wantSearchFocus = false } }
                .padding(.horizontal, Space.s)
            if !library.query.isEmpty {
                Button { library.search(tag: "") } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(Theme.muted)
                        .frame(width: 28, height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).linkPointer().accessibilityLabel("Clear search")
            }
            Button { if library.submitSearch() { focused = false } } label: {
                Text("Search").zfont(12, .bold).foregroundStyle(hover ? Theme.headerHover : Theme.headerAccent)
                    .shadow(color: Theme.headerLine, radius: 0, y: 1)
                    .padding(.horizontal, Space.m).frame(minWidth: 80, maxHeight: .infinity)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(LinearGradient(colors: [Color(hex: 0x506655), Color(hex: hover ? 0x435948 : 0x3D5045)],
                                               startPoint: .top, endPoint: .bottom))
                    .overlay(alignment: .leading) { Theme.headerLine.frame(width: 1) }
            }
            .buttonStyle(.plain).linkPointer().onHover { hover = $0 }.accessibilityIdentifier("searchButton")
        }
        .frame(height: Space.control)
        .background {
            if focused { Color.white }
            else {
                LinearGradient(colors: [Color(hex: 0xADBEAE), Theme.headerMuted], startPoint: .top, endPoint: .bottom)
            }
        }
        .clipShape(border)
        .overlay(border.strokeBorder(Theme.headerLine))
        .overlay { if focused { border.stroke(Theme.headerAccent, lineWidth: 1) } }
        .shadow(color: Theme.border, radius: 0, y: 1)
        .overlay(alignment: .topLeading) {
            if !choices.isEmpty {
                menu(choices).offset(y: 40).zIndex(10)
            }
        }
    }

    private var completion: Query.Completion? {
        let line = library.query
        guard let selection else { return Query.completion(in: line, at: line.endIndex) }
        guard case let .selection(range) = selection.indices, range.isEmpty else { return nil }
        return Query.completion(in: line, at: range.lowerBound)
    }

    private var suggestions: [TagSuggestion] {
        guard focused, let completion else { return [] }
        return library.suggestions(for: completion.prefix)
    }

    private func complete(_ choice: TagSuggestion) {
        guard let edit = completion?.replacing(with: choice.text) else { return }
        library.typedQuery = edit.line
        guard library.query == edit.line else { return }
        selection = TextSelection(insertionPoint: edit.caret)
        highlighted = nil
        focused = true
    }

    private func move(_ step: Int, in choices: [TagSuggestion]) -> KeyPress.Result {
        guard !choices.isEmpty else { return .ignored }
        let current = choices.firstIndex { $0.text == highlighted } ?? (step > 0 ? -1 : 0)
        highlighted = choices[(current + step + choices.count) % choices.count].text
        return .handled
    }

    private func menu(_ choices: [TagSuggestion]) -> some View {
        let row: CGFloat = layout.compact ? 44 : Space.control
        let space = availableHeight - Theme.headerHeight - (layout.compact ? 40 : 0) - Space.l
        return HeaderMenuPanel {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices, id: \.text) { s in
                            HeaderMenuRow(title: s.isAlias ? "\(s.text) → \(s.tag.name)" : s.text,
                                          symbol: s.tag.kind == .meta ? "tag.fill" : "tag",
                                          trailing: "\(s.usage)", highlighted: highlighted == s.text, height: row) { complete(s) }
                                .accessibilityIdentifier("suggestion.\(s.text)")
                                .accessibilityAddTraits(highlighted == s.text ? .isSelected : [])
                        }
                    }
                }
                .frame(height: min(row * CGFloat(min(choices.count, 7)), max(row, space)))
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: highlighted) { if let highlighted { proxy.scrollTo(highlighted) } }
                .onChange(of: choices) { if let first = choices.first { proxy.scrollTo(first.text, anchor: .top) } }
            }
        }
    }
}

// MARK: - Shared bits

struct PromptSheet: View {
    @Environment(\.compactLayout) private var compact
    let title: String
    @State private var text = ""
    @State private var submitting = false
    @State private var failure: String?
    var placeholder = ""
    var multiline = false
    let onSubmit: @MainActor (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss

    private var canSubmit: Bool { !submitting && text.contains { !$0.isWhitespace } }

    private func submit() {
        guard canSubmit else { return }
        submitting = true
        failure = nil
        Task {
            do { try await onSubmit(text); dismiss() }
            catch { failure = "\(error)"; submitting = false }
        }
    }

    var body: some View {
        #if os(iOS)
        ScrollView { form }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.surface.ignoresSafeArea())
            .presentationDetents(multiline ? [.large] : [.medium, .large])
        #else
        form.frame(minWidth: compact ? nil : 440).background(Theme.surface)
        #endif
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text(title).dfont(20)
            if multiline {
                TextEditor(text: $text).scrollContentBackground(.hidden).zfont(13).frame(minHeight: 160).fieldChrome()
                    .accessibilityLabel(title)
            } else {
                TextField(placeholder, text: $text).textFieldStyle(.plain).zfont(13).fieldChrome().onSubmit(submit)
                    .accessibilityLabel(title)
            }
            if let failure { Text(failure).zfont(13).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: Space.s) {
                if submitting { ProgressView().controlSize(.small) }
                Spacer()
                GlassButton(title: "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                GlassButton(title: "Add", prominent: true, action: submit).keyboardShortcut(.defaultAction).disabled(!canSubmit)
            }
        }
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .padding(Space.xl)
        .preferredColorScheme(.light)
    }
}

struct TagLine: View {
    let tags: [Tag]
    let onRemove: (Tag) -> Void
    @Environment(Library.self) private var library
    @State private var hovered: String?

    var body: some View {
        FlowLayout(spacing: Space.s) {
            ForEach(tags, id: \.id) { tag in
                let active = hovered == tag.name
                HStack(spacing: Space.xs) {
                    Button { library.search(tag: tag.name) } label: {
                        Text(tag.name).zfont(12).lineLimit(1).underline(active)
                            .foregroundStyle(active ? Theme.linkHover : Theme.tagColor(tag.kind))
                    }
                    Button { onRemove(tag) } label: {
                        Text("×").zfont(12).foregroundStyle(Theme.faint).frame(minWidth: 14, minHeight: 24)
                    }.accessibilityLabel("Remove \(tag.name)")
                }
                .buttonStyle(.plain).linkPointer().tagChip(hover: active)
                .onHover { hovered = $0 ? tag.name : nil }
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = Space.xs
    private func size(of view: LayoutSubview, width: CGFloat) -> CGSize {
        let ideal = view.sizeThatFits(.unspecified)
        return ideal.width <= width ? ideal : view.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = size(of: s, width: w)
            if x + sz.width > w, x > 0 { x = 0; y += rowH + lineSpacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
        return CGSize(width: w, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = size(of: s, width: bounds.width)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + lineSpacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

extension MemeKind {
    var symbol: String {
        switch self {
        case .image: "photo"; case .gif: "livephoto"; case .video: "film"; case .audio: "waveform"
        case .text: "text.alignleft"; case .article: "newspaper"; case .tweet: "bird"
        }
    }
    /// Category name for "in …" captions.
    var categoryName: String {
        switch self {
        case .image: "Pictures"; case .gif: "GIFs"; case .video: "Videos"; case .audio: "Audio"
        case .text: "Text"; case .article: "Articles"; case .tweet: "Tweets"
        }
    }
}

// MARK: - Traffic lights

#if os(macOS)
import AppKit

/// The header doubles as the title bar, so the window buttons are re-centered vertically in it
/// (AppKit parks them at the top of a 28pt strip). Re-applied whenever AppKit lays the titlebar out again.
struct TrafficLightAligner: NSViewRepresentable {
    let centerY: CGFloat
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { context.coordinator.attach(to: v.window, centerY: centerY) }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { context.coordinator.attach(to: v.window, centerY: centerY) }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private var centerY = Theme.headerHeight / 2
        private var applying = false

        func attach(to window: NSWindow?, centerY: CGFloat) {
            self.centerY = centerY
            guard let window else { return }
            if self.window !== window {
                observers.forEach(NotificationCenter.default.removeObserver)
                observers = []
                self.window = window
                #if DEBUG
                // macOS restores the last test window, including any compact layout from a previous run.
                let width = UserDefaults.standard.integer(forKey: "uiTestWidth")
                if UITesting.active, width > 0 {
                    window.setContentSize(NSSize(width: width, height: 800))
                    window.center()
                }
                #endif
                let nc = NotificationCenter.default
                for name in [NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification] {
                    observers.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.apply() }
                    })
                }
                for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    guard let b = window.standardWindowButton(type) else { continue }
                    b.postsFrameChangedNotifications = true
                    observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: b, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.apply() }
                    })
                }
            }
            apply()
        }

        private func apply() {
            guard !applying, let window, !window.styleMask.contains(.fullScreen) else { return }
            applying = true; defer { applying = false }
            for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let b = window.standardWindowButton(type), let sv = b.superview else { continue }
                // Button center `centerY` points below the window's top edge (window coords are bottom-up),
                // converted into the button's superview (flipped or not, origin.y = mid − h/2 either way).
                let mid = sv.convert(NSPoint(x: 0, y: window.frame.height - centerY), from: nil)
                let y = mid.y - b.frame.height / 2
                if abs(b.frame.origin.y - y) > 0.5 { b.setFrameOrigin(NSPoint(x: b.frame.origin.x, y: y)) }
            }
        }
    }
}
#else
struct TrafficLightAligner: View { let centerY: CGFloat; var body: some View { EmptyView() } }
#endif
