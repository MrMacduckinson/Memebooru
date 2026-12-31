import Foundation
import Observation
import SwiftUI
import AVFoundation
import VideoToolbox
import MemebooruCore
import MemebooruPlatformApple
#if os(macOS)
import SystemConfiguration
#endif

/// UI tests launch the app with `-uiTestCollection <path>` (Debug builds only): it opens that collection,
/// remembers nothing (preferences go to a throwaway domain) and stays off the network.
enum UITesting {
    static let collection: URL? = {
        #if DEBUG
        UserDefaults.standard.string(forKey: "uiTestCollection").map { URL(fileURLWithPath: $0) }
        #else
        nil
        #endif
    }()
    static let unitTests = collection == nil && Collection.isTestProcess
    static var active: Bool { collection != nil || unitTests }
}

/// Unit and UI tests each get a fresh set of preferences, separate from the user's.
enum AppDefaults {
    nonisolated(unsafe) static let store: UserDefaults = {
        guard UITesting.active else { return .standard }
        let name = "dev.mrmacduckinson.memebooru." + (UITesting.unitTests ? "test-prefs" : "uitest-prefs")
        guard let d = UserDefaults(suiteName: name) else { preconditionFailure("Missing test preferences") }
        d.removePersistentDomain(forName: name)
        return d
    }()
}

/// The staging list and detail page edit the same fields.
@Observable @MainActor
final class StagingEditor {
    private var saved: StagedItem
    var id: String { saved.id }
    var general = ""
    var meta = ""
    var text = ""
    var verbatim = ""
    var context = ""

    init(_ item: StagedItem) {
        saved = item
        refresh(item)
    }

    func refresh(_ item: StagedItem) {
        saved = item
        general = item.userTags.joined(separator: " ")
        meta = item.suggestedTags.joined(separator: " ")
        text = item.textExact ?? ""
        verbatim = item.textVerbatim ?? ""
        context = item.context ?? ""
    }

    var changed: Bool {
        general != saved.userTags.joined(separator: " ") || meta != saved.suggestedTags.joined(separator: " ") ||
        text != (saved.textExact ?? "") || verbatim != (saved.textVerbatim ?? "") || context != (saved.context ?? "")
    }

    func revert() { refresh(saved) }

    /// Apply only the fields edited here. Other fields may have changed since the page opened.
    func applying(to item: StagedItem) throws -> StagedItem {
        var copy = item
        func tags(_ line: String) throws -> [String] {
            var seen = Set<String>()
            return try line.split(whereSeparator: \.isWhitespace).map { try TagName.normalize(String($0)) }
                .filter { seen.insert($0).inserted }
        }
        if general != saved.userTags.joined(separator: " ") { copy.userTags = try tags(general) }
        if meta != saved.suggestedTags.joined(separator: " ") { copy.suggestedTags = try tags(meta) }
        if text != (saved.textExact ?? "") { copy.textExact = text.isEmpty ? nil : text }
        if verbatim != (saved.textVerbatim ?? "") { copy.textVerbatim = verbatim.isEmpty ? nil : verbatim }
        if context != (saved.context ?? "") { copy.context = context.isEmpty ? nil : context }
        return copy
    }
}

/// Each page owns its input, including a post opened from another post.
@Observable @MainActor
final class PostEditor {
    let id: MemeID
    private(set) var saved: Meme
    private(set) var tags: [Tag]
    var text = ""
    var verbatim = ""
    var context = ""
    var general = ""
    var meta = ""
    var editingTags = false

    init(_ meme: Meme, tags: [Tag]) {
        id = meme.id
        saved = meme
        self.tags = tags
        refresh(meme, tags: tags)
    }

    func refresh(_ meme: Meme, tags: [Tag]) {
        saved = meme
        text = meme.textExact ?? ""
        verbatim = meme.textVerbatim ?? ""
        context = meme.context ?? ""
        self.tags = tags
        cancelTags()
    }

    private func line(_ kind: TagKind) -> String {
        tags.filter { $0.kind == kind }.map(\.name).joined(separator: " ")
    }

    func cancelTags() {
        general = line(.normal)
        meta = line(.meta)
        editingTags = false
    }

    private var changedTags: Bool { general != line(.normal) || meta != line(.meta) }
    private var changedNotes: Bool {
        text != (saved.textExact ?? "") || verbatim != (saved.textVerbatim ?? "") ||
        context != (saved.context ?? "")
    }
    var changed: Bool { changedNotes || changedTags }

    func refreshMedia(_ post: Meme) {
        saved.payload = post.payload
        saved.kind = post.kind
        saved.presentation = post.presentation
    }

    /// Merge only the edited fields into the current row. A relayout, sync or conversion
    /// can change the post while this page is open.
    func write(to c: Collection) throws -> (Meme, [Tag]) {
        try c.db.transaction {
            guard var post = try c.memes.get(id), post.deletedAt == nil else {
                throw CollectionError("This post is no longer available.")
            }
            if text != (saved.textExact ?? "") { post.textExact = text.isEmpty ? nil : text }
            if verbatim != (saved.textVerbatim ?? "") { post.textVerbatim = verbatim.isEmpty ? nil : verbatim }
            if context != (saved.context ?? "") { post.context = context.isEmpty ? nil : context }
            if changedNotes { try c.memes.update(post) }
            if changedTags {
                // Apply the difference, so a sync can add or remove other tags independently.
                let before = Set(tags.map(\.id))
                var wanted = Set<Int64>()
                for (line, kind) in [(meta, TagKind.meta), (general, .normal)] {
                    for raw in line.split(whereSeparator: \.isWhitespace) {
                        let tag = try c.tags.ensure(String(raw), kind: kind)
                        if wanted.insert(tag.id).inserted, !before.contains(tag.id) {
                            try c.memes.addTag(id, tag.name, kind: kind)
                        }
                    }
                }
                for tag in try c.memes.tags(of: id) where before.contains(tag.id) && !wanted.contains(tag.id) {
                    try c.memes.removeTag(id, tag.name)
                }
            }
            return (try c.memes.get(id) ?? post, try c.memes.tags(of: id))
        }
    }
}

/// App-wide state: the open collection, search results, staging, thumbnails.
@Observable @MainActor
final class Library {
    private(set) var collection: Collection?
    private(set) var staging: StagingArea?
    /// Mac: ffmpeg/ffprobe ship inside the app (Contents/Helpers), Homebrew's are the fallback.
    /// iOS: FFmpeg is linked into the app and runs in-process.
    let platform: Platform = {
        var p = PlatformApple.make(ffmpegDirs: [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")])
        #if os(iOS) && canImport(MBFFmpeg)
        p.transcoder = FFmpegTranscoder(runner: InProcessFFmpegRunner())
        #endif
        return p
    }()
    let sync = SyncController()
    var analyzer: MediaAnalyzer { MediaAnalyzer(platform: platform) }

    // search
    var query = "" { didSet { if query != oldValue { scheduleSearch() } } }
    private(set) var results: [Meme] = []
    private(set) var nextCursor: MemeCursor?
    private(set) var resultCount = 0
    private(set) var memeCount = 0
    var searchPending: Bool { searchTask != nil }
    private var searchTask: Task<Void, Never>?

    // staging / dedup
    private(set) var stagedItems: [StagedItem] = [] { didSet { shownStagedCache = nil } }
    /// Staging shows one kind (thousands of imported tweets bury everything else) and/or matching words.
    var stagingKind: MemeKind? = AppDefaults.store.string(forKey: "stagingKind").flatMap(MemeKind.init(rawValue:)) {
        didSet { AppDefaults.store.set(stagingKind?.rawValue, forKey: "stagingKind"); pruneStagingSelection() }
    }
    var stagingFilter: String = AppDefaults.store.string(forKey: "stagingFilter") ?? "" {
        didSet { AppDefaults.store.set(stagingFilter, forKey: "stagingFilter"); pruneStagingSelection() }
    }
    /// Staging as a grid of thumbnails like Posts (true) or as a list of rows with editors.
    var stagingGrid: Bool = AppDefaults.store.object(forKey: "stagingGrid") == nil || AppDefaults.store.bool(forKey: "stagingGrid") {
        didSet {
            AppDefaults.store.set(stagingGrid, forKey: "stagingGrid")
            if !stagingGrid { stagingSelecting = false }
        }
    }
    /// The staged item open on its own page (like a post's page), if any.
    var openStaged: String? {
        didSet {
            if openStaged != oldValue {
                stagingEditor = openStaged.flatMap { id in stagedItems.first { $0.id == id }.map(StagingEditor.init) }
            }
        }
    }
    private(set) var stagingEditor: StagingEditor?
    /// Staging grid in selection mode (to combine pictures, or commit / discard several at once);
    /// the chosen items in the order they were picked (the order they're combined in).
    var stagingSelecting = false { didSet { if !stagingSelecting { stagingSelection = [] } } }
    var stagingSelection: [String] = []
    /// The combined-picture editor, when open.
    var compositeEditor: CompositeTarget?
    /// The crop / trim editor, when open.
    var editTarget: EditTarget?
    /// Pictures added through "Add › Combined picture…" go straight into the combined-picture editor.
    var presentCombineImporter = false
    private(set) var duplicateClusters: [DuplicateCluster] = []
    private(set) var tags: [TagIndexEntry] = []
    private var suggestionsByUsage: [TagSuggestion] = []
    var busy: String?                       // progress label
    private(set) var busyCancellable = false
    private var activeTask: Task<Void, Never>?
    private var wayback: WaybackWorker?
    var undoBar: UndoLog.Batch?
    var lastUndoLabel: String? { undoBar?.summary }
    var canUndo: Bool { busy == nil && activeTask == nil && committing.isEmpty }
    private var committing: Set<String> = []
    private(set) var waybackPending = 0
    /// Set while archive.org is refusing (429s): when the next try is due.
    private(set) var waybackRetryAt: Date?
    var waybackEnabled: Bool = AppDefaults.store.object(forKey: "waybackEnabled") as? Bool ?? true {
        didSet { AppDefaults.store.set(waybackEnabled, forKey: "waybackEnabled") }
    }
    var errorMessage: String?
    /// One-line information strip (e.g. "2 files are in uncommon formats"); `noticeAction` opens what it's about.
    var notice: String?
    var noticeAction: Section?
    /// Every picture made from a media file (thumbnails, posters, frames) — see `MediaLoader`.
    let loader = MediaLoader()
    /// Bumped when tweet chains change (a quote or parent loaded), so open cards rebuild.
    var threadVersion = 0
    /// Bumped whenever the staged list is reloaded (chains of staged tweets are read from it).
    private(set) var stagingVersion = 0
    private var previewsInFlight: Set<URL> = []
    private(set) var failedPreviews: Set<URL> = []

    func cancelActiveImport() {
        guard busyCancellable, let activeTask else { return }
        activeTask.cancel()
        busy = "Stopping…"
    }

    // navigation
    var selection: MemeID?
    var section: Section = .gallery
    /// Stack of open post-detail views, presented as an interactive overlay (browser-style back-swipe).
    private(set) var detailStack: [PostEditor] = []
    var wantSearchFocus = false
    var zoomIndex: Int = AppDefaults.store.object(forKey: "zoomIndex") as? Int ?? 3 {
        didSet { AppDefaults.store.set(zoomIndex, forKey: "zoomIndex") }
    }
    var zoom: CGFloat { Theme.zoomSteps[max(0, min(Theme.zoomSteps.count - 1, zoomIndex))] }
    func zoomIn() { zoomIndex = min(Theme.zoomSteps.count - 1, zoomIndex + 1) }
    func zoomOut() { zoomIndex = max(0, zoomIndex - 1) }
    func zoomReset() { zoomIndex = 3 }
    var presentFileImporter = false
    var presentCollectionPicker = false
    var presentXLogin = false
    // Loaded lazily on first x.com use, never at launch — reading the keychain eagerly pops a password
    // prompt every launch under ad-hoc dev signing (the app identity changes each build).
    private(set) var xSession: XSession?
    private var xSessionLoaded = false
    var xLoggedIn: Bool { xSession != nil }
    func loadXSessionIfNeeded() { if !xSessionLoaded { xSession = XKeychain.load(); xSessionLoaded = true } }

    enum Section: Hashable { case gallery, staging, duplicates, tags, sync, history }

    // Caches filled while views draw: not observed, or every fill would redraw every view.
    @ObservationIgnored private var aspectCache: [MemeID: CGFloat] = [:]
    @ObservationIgnored var extrasCache: [String: [StagedExtra]] = [:]
    @ObservationIgnored private var shownStagedCache: (kind: MemeKind?, filter: String, items: [StagedItem])?

    // MARK: - Open

    func openLastOrDefault() {
        // Unit tests run inside the app: they open their own throwaway collections, never the real one.
        guard collection == nil, !UITesting.unitTests else { return }
        defer { applyLaunchArguments() }
        // UI tests: their own throwaway collection, never remembered as the one to open next time.
        if let url = UITesting.collection {
            // …and never the user's own, even if a test is pointed at it by mistake.
            let own = [UserDefaults.standard.string(forKey: "collectionPath"), SharedCollection.url?.path].compactMap { $0 }
                .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            if own.contains(url.standardizedFileURL.path) { errorMessage = "UI tests can't open your own collection."; return }
            open(url, remember: false); return
        }
        #if os(iOS)
        // iOS: always the App Group collection, so the Share Extension writes to the same place.
        if let url = SharedCollection.url { open(url); return }
        #endif
        if let path = AppDefaults.store.string(forKey: "collectionPath"), Collection.exists(at: URL(fileURLWithPath: path)) {
            open(URL(fileURLWithPath: path)); return
        }
        let fallback = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Memebooru/Default.memebooru")
        open(SharedCollection.url ?? fallback)
    }

    /// `remember`: open this one again at the next launch.
    func open(_ url: URL, remember: Bool = true) {
        guard canUndo else {
            errorMessage = "Wait for the current operation to finish before switching collections."
            return
        }
        guard savePost(), finishStagedEditing(keepOpen: true) else { return }
        if !UITesting.active { SharedCollection.shareMachineID() }
        do {
            let c = try Collection.openOrCreate(at: url)
            if c.deviceName == Collection.localHostName {
                #if os(iOS)
                try? c.renameDevice(UIDevice.current.name)
                #else
                if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, name != c.deviceName {
                    try? c.renameDevice(name)
                }
                #endif
            }
            stopAudioPreview()
            selection = nil
            detailStack = []
            openStaged = nil
            stagingSelecting = false
            stagingEditor = nil
            stagedItems = []
            results = []
            resultCount = 0
            nextCursor = nil
            duplicateClusters = []
            containments = []
            scannedFiles = [:]
            committing.removeAll()
            busy = nil
            dismissUndo()
            notice = nil
            noticeAction = nil
            compositeEditor = nil
            editTarget = nil
            failedPreviews.removeAll()
            collection = c
            staging = StagingArea(collection: c, analyzer: analyzer)
            if remember { AppDefaults.store.set(url.path, forKey: "collectionPath") }
            loader.forgetAll()
            aspectCache = [:]
            reloadAll()
            if !UITesting.active { sync.attach(c) }   // UI tests stay off the network
            c.staging.pruneTrash()
            reloadUndoHistory()
            startWayback()
            fillStagedMediaSizes()
        } catch { errorMessage = "\(error)" }
    }

    /// Staged tweets from before media sizes were kept get them once, in the background.
    /// Posts' files saved without a size are measured, so they never change shape on screen.
    private func fillStagedMediaSizes() {
        guard let staging, let c = collection else { return }
        let analyzer = analyzer
        Task {
            let n = await MediaLoader.run { (try? staging.fillMediaSizes()) ?? 0 }
            guard collection === c else { return }
            if n > 0 { reloadStaging() }
            let m = await MediaLoader.run { (try? c.fillMissingMediaSizes(analyzer: analyzer)) ?? 0 }
            if collection === c, m > 0 { aspectCache = [:]; runSearch(reset: true) }
        }
    }

    /// Debug helpers for screenshots: `-section duplicates -scan`, `-query "stalin"`, `-open <memeIDPrefix>`.
    private func applyLaunchArguments() {
        let d = UserDefaults.standard
        #if DEBUG
        if let dir = d.string(forKey: "selfTestDir") { runMediaSelfTest(URL(fileURLWithPath: dir)) }
        // -commitStaged <file name>: convert + keep original, then open the new post (UI checks without taps).
        if let name = d.string(forKey: "commitStaged"), let staging, let item = stagedItems.first(where: { $0.originalName == name }) {
            Task.detached {
                let meme = try? staging.commit(item.id, convert: true, keepOriginal: true)
                await MainActor.run {
                    self.reloadAll()
                    if let meme { self.openDetailReplacing(meme.id) }
                }
            }
        }
        #endif
        if let s = d.string(forKey: "section") {
            switch s { case "staging": section = .staging; case "duplicates": section = .duplicates; case "tags": section = .tags; case "sync": section = .sync; case "history": section = .history; default: break }
        }
        if let q = d.string(forKey: "query") { query = q }
        if d.bool(forKey: "focusSearch") { wantSearchFocus = true }
        if d.bool(forKey: "scan") { scanDuplicates() }
        if let code = d.string(forKey: "syncCode") { sync.listener?.setCode(code); sync.refresh() }
        #if DEBUG
        // -stagingSelect <n>: the grid choosing its first n pictures; -combineFirst <n>: the editor on them.
        let pictures = stagedItems.filter(Library.combinable)
        if d.integer(forKey: "stagingSelect") > 0 {
            section = .staging; stagingSelecting = true; stagingSelection = pictures.prefix(d.integer(forKey: "stagingSelect")).map(\.id)
        }
        // -editFirst image|video|audio|gif: the crop / trim editor on the first staged item of that kind.
        if let k = d.string(forKey: "editFirst").flatMap(MemeKind.init(rawValue:)), let item = stagedItems.first(where: { $0.kind == k }) {
            section = .staging; editTarget = .staged(item.id)
        }
        if d.integer(forKey: "combineFirst") > 1 { compositeEditor = .new(pictures.prefix(d.integer(forKey: "combineFirst")).map(\.id)) }
        #endif
        // -openStaged first | <id prefix>: a staged item's page.
        if let p = d.string(forKey: "openStaged") {
            section = .staging
            openStaged = (p == "first" ? shownStaged.first : shownStaged.first { $0.id.hasPrefix(p) })?.id
        }
        if let prefix = d.string(forKey: "open"), let m = results.first(where: { $0.id.rawValue.hasPrefix(prefix) }) { openDetailReplacing(m.id) }
    }

    func reloadAll() {
        reloadPosts()
        reloadStaging()
    }

    private func reloadPosts() {
        runSearch(reset: true)
        reloadTags()
    }

    var name: String { collection?.name ?? "Memebooru" }

    // MARK: - Search

    private func scheduleSearch() {
        selection = nil
        nextCursor = nil  // The old grid may still trigger onAppear during the debounce.
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.runSearch(reset: true)
        }
    }

    func runSearch(reset: Bool) {
        // Refresh the loaded pages on edits and foregrounding. Only a new query starts over.
        let limit = reset && !searchPending ? max(80, results.count) : 80
        if reset { searchTask?.cancel(); searchTask = nil }
        guard let c = collection, reset || nextCursor != nil else { return }
        do {
            let parsed = Query.parse(query)
            let page = try c.search.search(parsed, limit: limit, after: reset ? nil : nextCursor)
            let matches = reset ? page.memes : results + page.memes
            if page.next == nil { resultCount = matches.count }
            else if reset { resultCount = try c.search.count(parsed) }
            results = matches
            nextCursor = page.next
            if reset, let id = detailStack.last?.id { loadMoreIfNeeded(currentID: id) }
        } catch {
            if reset { results = []; nextCursor = nil; resultCount = 0 }
            errorMessage = "\(error)"
        }
    }

    @discardableResult
    func submitSearch() -> Bool {
        guard go(.gallery) else { return false }
        if searchPending { runSearch(reset: true) }
        return true
    }

    func loadMoreIfNeeded(currentID: MemeID) {
        guard results.last?.id == currentID, nextCursor != nil else { return }
        runSearch(reset: false)
    }

    /// Tap on a tag anywhere → gallery filtered by that tag.
    func search(tag name: String) {
        typedQuery = name
        if query == name, searchPending { runSearch(reset: true) }
    }

    /// Search box binding: typing shows results immediately, wherever you were.
    var typedQuery: String {
        get { query }
        set {
            guard savePost(), finishStagedEditing() else { return }
            query = newValue
            if section != .gallery || !detailStack.isEmpty || openStaged != nil { section = .gallery; detailStack = []; openStaged = nil }
        }
    }

    /// Top-nav navigation: switch section, pop any pushed detail page.
    @discardableResult
    func go(_ s: Section) -> Bool {
        guard savePost(), finishStagedEditing() else { return false }
        detailStack = []
        openStaged = nil
        section = s
        if s == .staging { reloadStaging() }
        if s == .history { reloadUndoHistory() }
        return true
    }

    var hasPendingChanges: Bool {
        detailStack.last?.changed == true || stagingEditor?.changed == true
    }

    /// A post may cover a draft. Save the two independently, without dismissing either editor.
    @discardableResult
    func savePendingChanges() -> Bool {
        let editingTags = detailStack.last?.editingTags == true
        let postSaved = savePost()
        if editingTags { detailStack.last?.editingTags = true }
        let draftSaved = stagingEditor?.changed != true || finishStagedEditing(keepOpen: true)
        return postSaved && draftSaved
    }

    /// A failed save keeps the page and its input intact so the user can correct it.
    @discardableResult
    func savePost() -> Bool {
        guard let editor = detailStack.last, editor.changed else { return true }
        guard let c = collection else { return false }
        do {
            let (post, tags) = try editor.write(to: c)
            let tagsChanged = tags != editor.tags
            editor.refresh(post, tags: tags)
            if tagsChanged { reloadPosts() }
            else { refreshResult(post.id) }
            return true
        } catch { errorMessage = "\(error)"; return false }
    }

    func suggestions(for prefix: String) -> [TagSuggestion] {
        let key = prefix.lowercased()
        guard !key.isEmpty else { return [] }
        return Array(suggestionsByUsage.lazy.filter { $0.text != key && $0.text.hasPrefix(key) }.prefix(12))
    }

    // MARK: - Meme access

    /// Only History reads deleted rows, for its read-only previews.
    func meme(_ id: MemeID) -> Meme? {
        guard let post = try? collection?.memes.get(id), post.deletedAt == nil else { return nil }
        return post
    }
    func tags(of id: MemeID) -> [Tag] { (try? collection?.memes.tags(of: id)) ?? [] }
    func assets(of id: MemeID) -> [Asset] { (try? collection?.memes.assets(of: id)) ?? [] }
    func primaryAsset(of id: MemeID) -> Asset? { try? collection?.memes.primaryAsset(of: id) }
    private func relations(of id: MemeID) -> [Relation] { (try? collection?.memes.relations(of: id)) ?? [] }

    struct RelatedPost: Identifiable {
        let post: Meme
        let relation: Relation
        var id: String { "\(relation.from.rawValue)|\(relation.to.rawValue)|\(relation.kind.rawValue)" }
        var label: String {
            relation.to == post.id ? relation.kind.rawValue.capitalized : "\(relation.kind.rawValue.capitalized) of this"
        }
    }

    func relatedPosts(of id: MemeID) -> [RelatedPost] {
        relations(of: id).compactMap { relation in
            let other = relation.from == id ? relation.to : relation.from
            guard other != id, let post = meme(other) else { return nil }
            return RelatedPost(post: post, relation: relation)
        }
    }

    func fileURL(_ a: Asset) -> URL? { collection?.media.url(sha256: a.sha256, ext: a.ext) }

    // MARK: - Audio preview (inline play from the gallery / cards)
    private var audioPlayer: AVPlayer?
    private var audioEndObserver: NSObjectProtocol?
    private(set) var audioPlayingID: MemeID?

    func toggleAudioPreview(_ id: MemeID) {
        if audioPlayingID == id { stopAudioPreview(); return }
        stopAudioPreview()
        guard let a = primaryAsset(of: id), let url = fileURL(a), FileManager.default.fileExists(atPath: url.path) else { return }
        let p = AVPlayer(url: url); p.play()
        audioPlayer = p; audioPlayingID = id
        audioEndObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAudioPreview() }
        }
    }
    func stopAudioPreview() {
        audioPlayer?.pause(); audioPlayer = nil; audioPlayingID = nil
        if let o = audioEndObserver { NotificationCenter.default.removeObserver(o); audioEndObserver = nil }
    }

    /// The meme's thumbnail if it's already made (memory or disk) — never makes one; see `loadThumbnail`.
    func thumbnail(for meme: Meme) -> PlatformImage? {
        guard let c = collection, let a = primaryAsset(of: meme.id) else { return nil }
        let key = "thumb:" + a.sha256
        if let img = loader.cached(key) { return img }
        guard let img = PlatformImage(contentsOfFile: c.media.thumbURL(sha256: a.sha256).path) else { return nil }
        loader.store(img, for: key)
        return img
    }

    /// The meme's thumbnail, made on the media pool if it doesn't exist yet (any format, ffmpeg when the OS can't).
    func loadThumbnail(_ meme: Meme) async -> PlatformImage? {
        if let img = thumbnail(for: meme) { return img }
        guard let c = collection, let a = primaryAsset(of: meme.id) else { return nil }
        let analyzer = analyzer, file = c.media.url(sha256: a.sha256, ext: a.ext), media = c.media, sha = a.sha256, kind = meme.kind
        let img = await loader.image("thumb:" + sha) {
            (try? analyzer.ensureThumbnail(for: file, sha256: sha, kind: kind, in: media)).flatMap { PlatformImage(contentsOfFile: $0.path) }
        }
        if img != nil { aspectCache[meme.id] = nil }      // the real shape is known now
        return img
    }

    /// Full-size picture for the viewer. Files the OS image reader can't open (SVG on iOS, rarer
    /// formats) are rasterized through the media tools once and cached.
    /// Read once and kept, so redrawing a page never re-reads its pictures from disk.
    func displayImage(_ url: URL) -> PlatformImage? {
        let key = "display:" + url.path
        if let img = loader.cached(key) { return img }
        if let img = PlatformImage(contentsOfFile: url.path) { loader.store(img, for: key); return img }
        guard let bitmap = try? analyzer.converter.raster(url, maxSide: 2048),
              let png = (try? platform.thumbs.encode(bitmap, as: .png, quality: 1)) ?? nil,
              let img = PlatformImage(data: png) else { return nil }
        loader.store(img, for: key)
        return img
    }

    /// After a post's file changed shape (a combined picture laid out again).
    func forgetAspect(_ id: MemeID) { aspectCache[id] = nil }

    /// Width / height of the primary asset (from DB, else from the thumbnail). Cards get 4:3.
    func aspect(for meme: Meme) -> CGFloat {
        if let a = aspectCache[meme.id] { return a }
        var a: CGFloat
        switch meme.kind {
        case .text, .article: a = 1.1            // near-square text card (content centered fills it)
        case .audio: a = 1.0                     // square audio card
        case .tweet: a = 0.75                    // portrait card
        default:
            a = 4.0 / 3.0
            if let asset = primaryAsset(of: meme.id) {
                if let w = asset.width, let h = asset.height, w > 0, h > 0 { a = CGFloat(w) / CGFloat(h) }
                else if let c = collection, let size = MediaLoader.pixelSize(c.media.url(sha256: asset.sha256, ext: asset.ext))
                            ?? MediaLoader.pixelSize(c.media.thumbURL(sha256: asset.sha256)) {
                    a = size.width / size.height
                }
                else { return a }                    // thumbnail still being made: don't remember the guess
            }
        }
        aspectCache[meme.id] = a
        return a
    }

    func update(_ meme: Meme) -> Bool {
        guard let collection else { return false }
        do {
            try collection.memes.update(meme)
            refreshOpenMedia(meme.id)
            refreshResult(meme.id)
            return true
        } catch { errorMessage = "\(error)"; return false }
    }

    func removeTag(_ id: MemeID, _ name: String) {
        guard let c = collection, savePost() else { return }
        do {
            try c.memes.removeTag(id, name)
            if let editor = detailStack.last, editor.id == id {
                editor.refresh(editor.saved, tags: try c.memes.tags(of: id))
            }
            reloadPosts()
        } catch { errorMessage = "\(error)" }
    }

    func setTagKind(_ tag: Tag, _ kind: TagKind) {
        do { try collection?.tags.setKind(tag, kind); reloadTags() } catch { errorMessage = "\(error)" }
    }

    @discardableResult
    func delete(_ id: MemeID) -> Bool {
        guard let collection, savePost() else { return false }
        do {
            let summary = try collection.db.transaction {
                guard let post = try collection.memes.get(id), post.deletedAt == nil else {
                    throw CollectionError("This post is no longer available.")
                }
                return try collection.deleteMeme(id)
            }
            detailStack.removeAll { $0.id == id }
            threadVersion += 1
            reloadPosts()
            if selection == id { selection = nil }
            showUndo(summary)
            return true
        } catch { errorMessage = "\(error)"; return false }
    }

    private func threadLoader() -> TweetThreadLoader? {
        guard let c = collection, let staging else { return nil }
        let http = platform.http
        let importer = TweetImporter(staging: staging, source: FxTwitterSource(http: http), http: http)
        return TweetThreadLoader(collection: c, importer: importer)
    }

    /// Tweet this one quotes (if loaded).
    func quotedTweet(of id: MemeID) -> Meme? {
        guard let r = relations(of: id).first(where: { $0.from == id && $0.kind == .quote }) else { return nil }
        return meme(r.to)
    }
    /// Tweet this one directly replies to (if loaded).
    func replyParent(of id: MemeID) -> Meme? {
        guard let r = relations(of: id).first(where: { $0.from == id && $0.kind == .replyTo }) else { return nil }
        return meme(r.to)
    }
    /// Ancestors up the reply chain, nearest first.
    func replyAncestors(of id: MemeID) -> [Meme] {
        var out: [Meme] = [], seen: Set<MemeID> = [id]
        while out.count < 50, let p = replyParent(of: out.last?.id ?? id), seen.insert(p.id).inserted {
            out.append(p)
        }
        return out
    }
    func threadPending(of id: MemeID) -> (parent: Bool, quoted: Bool) {
        (try? threadLoader()?.pending(for: id)) ?? (false, false)
    }

    func loadReplyParent(of id: MemeID) { runThread("Loading previous tweet…") { try await $0.loadReplyParent(of: id) } }
    func loadReplyChain(of id: MemeID) { runThread("Loading thread…") { _ = try await $0.loadReplyChain(of: id) } }
    func loadQuoted(of id: MemeID) { runThread("Loading quoted tweet…") { _ = try await $0.loadQuoted(of: id) } }

    private func runThread(_ label: String, _ body: @escaping @Sendable (TweetThreadLoader) async throws -> Void) {
        guard busy == nil, let loader = threadLoader() else { return }
        busy = label
        Task.detached {
            let result = await Result { try await body(loader) }
            await MainActor.run {
                self.busy = nil
                if case .failure(let e) = result { self.errorMessage = "\(e)" }
                self.threadVersion += 1
                self.reloadPosts()
            }
        }
    }

    /// "Add not as a tweet": stage the tweet's photos/videos as plain memes to tag and commit.
    /// Returns the number of media items staged.
    @discardableResult
    func extractTweetMedia(_ id: MemeID) -> Int {
        guard let staging, let meme = meme(id) else { return 0 }
        let date = Date(timeIntervalSince1970: Double(meme.createdAt) / 1000)
        var handle = ""
        if case .tweet(let p) = meme.payload { handle = p.handle }
        var n = 0
        for a in assets(of: id) where a.role == .media || (a.role == .primary && MediaType.detect(ext: a.ext) != nil) {
            let url = collection!.media.url(sha256: a.sha256, ext: a.ext)
            do {
                if try staging.addFromCollectionFile(url, source: handle.isEmpty ? "tweet" : "x:@\(handle)", date: date,
                                                     extraTags: handle.isEmpty ? [] : ["@\(handle.lowercased())"]) != nil { n += 1 }
            } catch { errorMessage = "\(error)" }
        }
        if n > 0 { reloadStaging(); section = .staging } else { errorMessage = "This tweet has no image/video to extract." }
        return n
    }

    private func refreshResult(_ id: MemeID) {
        if !query.isEmpty { runSearch(reset: true); return }
        if let i = results.firstIndex(where: { $0.id == id }), let m = meme(id) { results[i] = m }
    }

    func refreshOpenMedia(_ id: MemeID) {
        guard let post = meme(id) else { return }
        for page in detailStack where page.id == id { page.refreshMedia(post) }
    }

    // MARK: - Undo (persists across restarts)

    /// Pin the strip to this action. Opening History must never silently retarget it.
    func showUndo(_ summary: String) {
        reloadUndoHistory()
        undoBar = undoBatches.first.flatMap { !$0.undone && $0.summary == summary ? $0 : nil }
    }
    func dismissUndo() { undoBar = nil }

    // MARK: - Undo history (Recently deleted)

    /// Batch list only (cheap). Item previews are loaded per-batch when a row is expanded.
    private(set) var undoBatches: [UndoLog.Batch] = []

    func reloadUndoHistory() {
        do { undoBatches = try collection?.undo.allBatches() ?? [] }
        catch { undoBatches = []; errorMessage = "\(error)" }
        if let id = undoBar?.id, !undoBatches.contains(where: { $0.id == id && !$0.undone }) { dismissUndo() }
    }

    /// The reversible items of a batch, each paired with its (soft-deleted) meme for a preview thumbnail.
    func undoEntries(of batchID: Int64) -> [UndoEntryVM] {
        guard let c = collection else { return [] }
        do {
            let entries = try c.undo.entries(of: batchID)
            if undoBatches.first(where: { $0.id == batchID })?.kind == "discard" {
                // Older versions could restore just the parent. Target a pending part.
                let items = entries.map { (entry: $0, draft: $0.removedDraft) }
                var pending: [String: UndoLog.Entry] = [:]
                for (entry, draft) in items where !entry.undone {
                    if let draft { pending[draft.parentID ?? draft.id] = entry }
                }
                let roots = Set(items.compactMap { $0.draft?.id })
                return items.compactMap { entry, draft in
                    if let parent = draft?.parentID, roots.contains(parent) { return nil }
                    let action = draft.flatMap { pending[$0.id] } ?? entry
                    return UndoEntryVM(entry: action, meme: nil, draft: draft, tags: nil)
                }
            }
            let drafts = entries.first?.op == "stage_tags" ? Dictionary(uniqueKeysWithValues: stagedItems.map { ($0.id, $0) }) : [:]
            return try entries.map { e in
                let addition = e.tagAddition
                return UndoEntryVM(entry: e, meme: try e.memeID.flatMap { try c.memes.get(MemeID($0)) },
                                   draft: addition.flatMap { drafts[$0.id] }, tags: addition?.tags)
            }
        } catch { errorMessage = "\(error)"; return [] }
    }

    func restoreUndoEntry(_ entryID: Int64) {
        performUndo { try $0.restoreEntry(entryID) }
    }
    func restoreUndoBatch(_ batchID: Int64) {
        performUndo { try $0.undo(batchID) }
    }
    func undoLast() {
        if let batch = undoBar { restoreUndoBatch(batch.id) }
    }

    private func performUndo(_ action: (UndoLog) throws -> Void) {
        guard let collection, canUndo, savePost(), finishStagedEditing(keepOpen: true) else { return }
        do {
            try action(collection.undo)
            dismissUndo()
            // Undoing a commit can remove the open post or a page underneath it.
            detailStack.removeAll { meme($0.id) == nil }
            if let selection, meme(selection) == nil { self.selection = nil }
            threadVersion += 1
            reloadAll()
            reloadUndoHistory()
            if let editor = stagingEditor, let item = stagedItems.first(where: { $0.id == editor.id }) {
                editor.refresh(item)
            }
            if section == .duplicates { scanDuplicates() }
        } catch { errorMessage = "\(error)" }
    }

    /// Pausing keeps the queue: resuming carries on with the same tweets.
    func setWayback(enabled: Bool) {
        waybackEnabled = enabled
        refreshWayback()
    }

    func refreshWayback() {
        guard let c = collection else { return }
        waybackPending = (try? c.wayback.pendingCount()) ?? 0
        waybackRetryAt = (try? c.wayback.nextRetryAt()).flatMap { $0 }.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    var postBackTitle: String {
        if detailStack.count > 1 { return "Back" }
        if openStaged != nil { return "Staging" }
        switch section {
        case .gallery: return query.isEmpty ? "Posts" : "Search"
        case .staging: return "Staging"
        case .duplicates: return "Duplicates"
        case .history: return "History"
        case .tags: return "Tags"
        case .sync: return "Sync"
        }
    }

    func postPosition(_ id: MemeID) -> String? {
        guard let index = results.firstIndex(where: { $0.id == id }) else { return nil }
        return "\(index + 1) of \(resultCount)"
    }

    /// Open a post's detail view on top of the current one (or the gallery).
    func openDetail(_ id: MemeID, replacing: Bool = false) {
        guard let c = collection, savePost() else { return }
        do {
            guard let post = try c.memes.get(id), post.deletedAt == nil else {
                throw CollectionError("This post is no longer available.")
            }
            let editor = PostEditor(post, tags: try c.memes.tags(of: id))
            stopAudioPreview()
            if replacing, !detailStack.isEmpty { detailStack.removeLast() }
            if detailStack.isEmpty, section == .gallery { selection = id }
            detailStack.append(editor)
            loadMoreIfNeeded(currentID: id)
        } catch { errorMessage = "\(error)" }
    }
    /// Replace the current detail with another (prev/next navigation — doesn't grow the stack).
    func openDetailReplacing(_ id: MemeID) {
        openDetail(id, replacing: true)
    }
    /// The meme `delta` positions away in the current search results (−1 = previous, +1 = next).
    func neighbor(of id: MemeID, _ delta: Int) -> MemeID? {
        guard let i = results.firstIndex(where: { $0.id == id }) else { return nil }
        let j = i + delta
        return results.indices.contains(j) ? results[j].id : nil
    }
    /// Mutate the shared stack once, even when two windows display it.
    func popDetailImmediate() {
        if !detailStack.isEmpty {
            guard savePost() else { return }
            detailStack.removeLast()
            while let editor = detailStack.last {
                guard let post = meme(editor.id) else { detailStack.removeLast(); continue }
                editor.refresh(post, tags: tags(of: editor.id))
                loadMoreIfNeeded(currentID: editor.id)
                break
            }
        }
        else if openStaged != nil, finishStagedEditing() { openStaged = nil }
    }

    // MARK: - Wayback background worker

    /// (Re)starts the archiver for the open collection (the worker itself lives in the core; the server runs it too).
    func startWayback() {
        guard let c = collection, !UITesting.active else { return }   // UI tests never talk to archive.org
        wayback?.stop()
        refreshWayback()
        let w = WaybackWorker(collection: c, http: platform.http)
        w.isEnabled = { AppDefaults.store.object(forKey: "waybackEnabled") as? Bool ?? true }
        w.onJob = { [weak self] _, _ in
            Task { @MainActor in self?.refreshWayback() }
        }
        w.start()
        wayback = w
    }

    // MARK: - Bulk staging actions (undoable)

    func commitAllClean() { commitBatch(shownStaged, skipDuplicates: true) }
    func commitSelected() { commitBatch(selectedStaged, skipDuplicates: false) }

    private func commitBatch(_ items: [StagedItem], skipDuplicates: Bool) {
        guard let c = collection, let staging, !items.isEmpty, canUndo, finishStagedEditing() else { return }
        busy = skipDuplicates ? "Checking for duplicates…" : "Committing…"
        busyCancellable = true
        dismissUndo()
        let analyzer = analyzer
        activeTask = Task.detached {
            let result = Result { () -> String? in
                let clean = try skipDuplicates ? items.filter {
                    try Task.checkCancellation()
                    return try staging.duplicates(of: $0).isEmpty
                } : items
                guard !clean.isEmpty else { return nil }
                let total = clean.count
                var done = 0
                let label = try c.commitStaged(clean, analyzer: analyzer, onProgress: { n in
                    done = n
                    if n == 1 || n % 10 == 0 {
                        Task { @MainActor in
                            if self.collection === c, self.busyCancellable, self.activeTask?.isCancelled == false {
                                self.busy = "Committing \(n) of \(total)…"
                            }
                        }
                    }
                }, isCancelled: { Task.isCancelled })
                return done > 0 ? label : nil
            }
            await MainActor.run {
                self.busy = nil; self.busyCancellable = false; self.activeTask = nil
                guard self.collection === c else { return }
                self.reloadAll()
                switch result {
                case .success(let label?):
                    self.showUndo(label)
                    if !Task.isCancelled { self.stagingSelecting = false }
                case .success(nil) where !Task.isCancelled:
                    self.notice = "All matches have possible duplicates. Nothing was committed."
                    self.noticeAction = nil
                case .success(nil), .failure(is CancellationError): break
                case .failure(let e): self.errorMessage = "\(e)"
                }
                if self.undoBar == nil { self.reloadUndoHistory() }
            }
        }
    }

    func discardAllStaged() { discard(shownStaged) }
    func discardSelected() {
        if discard(selectedStaged) { stagingSelecting = false }
    }

    @discardableResult
    private func discard(_ items: [StagedItem]) -> Bool {
        guard busy == nil, let c = collection, !items.isEmpty else { return false }
        if let item = items.first(where: { $0.id == stagingEditor?.id }), saveStagedEditor(item) == nil { return false }
        do {
            let summary = try c.discardStaged(items)
            reloadStaging(); showUndo(summary)
            return true
        } catch { errorMessage = "\(error)"; return false }
    }
    struct TweetDeletion {
        fileprivate let collection: Collection
        fileprivate let ids: [MemeID]
        var count: Int { ids.count }

        /// Match the Posts gallery, leaving hidden thread context and drafts alone.
        fileprivate init(_ c: Collection) throws {
            collection = c
            let chain = try c.tags.resolve(Collection.chainTag)?.id
            ids = try c.db.query("""
                SELECT id FROM meme m WHERE kind = 'tweet' AND deleted_at IS NULL
                AND NOT EXISTS (SELECT 1 FROM meme_tag WHERE meme_id = m.id AND tag_id = ?)
                ORDER BY id
                """, [chain]) { MemeID($0.string(0)) }
        }
    }

    func reviewTweetDeletion() -> TweetDeletion? {
        guard let c = collection, canUndo, savePost() else { return nil }
        do {
            let request = try TweetDeletion(c)
            guard !request.ids.isEmpty else { throw CollectionError("No tweets to delete.") }
            return request
        } catch { errorMessage = "\(error)"; return nil }
    }

    func deleteTweets(_ request: TweetDeletion) {
        guard let c = collection, canUndo, savePost() else { return }
        do {
            let summary = try c.db.transaction {
                guard request.collection === c, try TweetDeletion(c).ids == request.ids else {
                    throw CollectionError("The collection changed. Review the tweets again.")
                }
                return try c.deleteMemes(request.ids, label: "Deleted \(plural(request.count, "tweet"))")
            }
            let removed = Set(request.ids)
            detailStack.removeAll { removed.contains($0.id) }
            if let selection, removed.contains(selection) { self.selection = nil }
            showUndo(summary)
            reloadAll()
        } catch { errorMessage = "\(error)" }
    }

    // MARK: - x.com

    func setXSession(_ s: XSession) { XKeychain.save(s); xSession = s; xSessionLoaded = true }
    func logoutX() { XKeychain.clear(); xSession = nil; xSessionLoaded = true }

    func importLikes() { importX(.likes) }
    func importBookmarks() { importX(.bookmarks) }

    /// Fetch into Staging. Stopping leaves the completed drafts available for review.
    private func importX(_ feed: XImporter.Feed) {
        guard busy == nil, activeTask == nil else { return }
        loadXSessionIfNeeded()
        guard let staging, let session = xSession else { presentXLogin = true; return }
        let name = feed.rawValue
        busy = "Importing x.com \(name)…"
        busyCancellable = true
        let http = platform.http
        activeTask = Task.detached { [staging] in
            var client = XClient(http: http, session: session, endpoints: XEndpointDefaults.endpoints())
            client.onEndpointsDiscovered = { XEndpointDefaults.save($0) }
            var importer = XImporter(staging: staging, client: client, http: http)
            let last = ProgressBox()
            let result = await Result {
                try await importer.importFeed(feed, limit: 0, extraTags: [feed == .likes ? "liked" : "bookmarked"],
                                              onProgress: { p in
                    last.value = p
                    Task { @MainActor in
                        guard self.staging === staging, self.activeTask?.isCancelled == false else { return }
                        self.busy = xImportLabel(name, p)
                    }
                })
            }
            await MainActor.run {
                self.busy = nil; self.busyCancellable = false; self.activeTask = nil
                self.reloadStaging()
                switch result {
                case .success(let p):
                    if p.staged == 0 && p.skipped == 0 {
                        self.errorMessage = "x.com returned an empty \(name) timeline. Your \(name) may be private or empty, or the session expired."
                    } else {
                        self.notice = xImportSummary(name, p, stopped: false)
                    }
                case .failure(let e) where e is CancellationError || Task.isCancelled:
                    self.notice = xImportSummary(name, last.value ?? .init(), stopped: true)
                case .failure(let e):
                    let saved = last.value?.staged ?? 0
                    self.errorMessage = "\(e)" + (saved > 0 ? "\n\n\(saved) saved before it stopped; import again to continue." : "")
                }
                self.noticeAction = .staging
            }
        }
    }

    // MARK: - Staging

    func toggleStagedRow(_ item: StagedItem) {
        let close = stagingEditor?.id == item.id
        if finishStagedEditing(), !close { stagingEditor = StagingEditor(item) }
    }

    @discardableResult
    func saveStagedEditor(_ item: StagedItem) -> StagedItem? {
        guard let editor = stagingEditor, editor.id == item.id else { return item }
        guard let collection, let staging else { return nil }
        do {
            let edited = try collection.db.transaction {
                guard let current = try staging.get(item.id) else { throw CollectionError("The draft is no longer available.") }
                let updated = try editor.applying(to: current)
                if updated != current, try !staging.update(updated) { throw CollectionError("Could not save this draft.") }
                return updated
            }
            editor.refresh(edited)
            if edited != item {
                reloadStaging()
                if edited.userTags != item.userTags { reloadUndoHistory() }
            }
            return edited
        } catch { errorMessage = "\(error)"; return nil }
    }

    @discardableResult
    func finishStagedEditing(keepOpen: Bool = false) -> Bool {
        guard let editor = stagingEditor else { return true }
        if let item = stagedItems.first(where: { $0.id == editor.id }) {
            guard saveStagedEditor(item) != nil else { return false }
        } else if editor.changed {
            errorMessage = "The draft is no longer available."
            return false
        }
        if !keepOpen { stagingEditor = nil }
        return true
    }

    func reloadStaging() {
        do { stagedItems = try (staging?.list() ?? []).filter { !committing.contains($0.id) } }
        catch { errorMessage = "\(error)"; return }
        pruneStagingSelection()
        extrasCache = [:]
        stagingVersion += 1
        if let id = openStaged, !stagedItems.contains(where: { $0.id == id }) { openStaged = nil }
        if let id = stagingEditor?.id, !stagedItems.contains(where: { $0.id == id }) { stagingEditor = nil }
        refreshWayback()
    }

    func pickerSelection<T>(_ result: Result<T, Error>) -> T? {
        do { return try result.get() }
        catch CocoaError.userCancelled, is CancellationError { return nil }
        catch { errorMessage = error.localizedDescription; return nil }
    }

    private func importDestination() throws -> StagingArea {
        guard let staging else { throw CollectionError("Open a collection first.") }
        guard busy == nil else { throw CollectionError("Wait for the current operation to finish.") }
        return staging
    }

    private func revealDrafts(_ items: [StagedItem]) {
        guard go(.staging) else {
            reloadStaging()
            notice = "Added to Staging."
            noticeAction = .staging
            return
        }
        stagingSelecting = false
        if let kind = stagingKind, items.contains(where: { $0.kind != kind }) { stagingKind = nil }
        if !stagingFilter.isEmpty, Self.matching(items, stagingFilter).count != items.count { stagingFilter = "" }
    }

    func stage(text: String) throws {
        guard text.contains(where: { !$0.isWhitespace }) else { throw CollectionError("Enter some text.") }
        let item = try importDestination().add(text: text, source: "paste")
        revealDrafts([item])
    }

    func importTweet(_ url: String) async throws {
        let staging = try importDestination()
        guard let id = TweetImporter.tweetID(from: url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CollectionError("Enter a tweet URL or numeric ID.")
        }
        busy = "Fetching tweet…"
        defer { busy = nil }
        let http = platform.http
        let importer = TweetImporter(staging: staging, source: FxTwitterSource(http: http), http: http)
        let item = try await importer.importTweet(id)
        revealDrafts([item])
    }

    @discardableResult
    func stage(urls: [URL], then: (@MainActor ([StagedItem]) -> Void)? = nil) -> Bool {
        importFiles(urls, label: "Importing…", then: then) { staging in
            try FolderImporter(staging: staging).importFiles(urls)
        }
    }

    func importTelegramExport(_ dir: URL) {
        importFiles([dir], label: "Importing Telegram export…") { staging in
            try TelegramExportImporter(staging: staging).importExport(at: dir)
        }
    }

    @discardableResult
    private func importFiles(_ urls: [URL], label: String, then: (@MainActor ([StagedItem]) -> Void)? = nil,
                             read: @escaping @Sendable (StagingArea) throws -> ImportReport) -> Bool {
        let staging: StagingArea
        do {
            staging = try importDestination()
            guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { throw CollectionError("Choose local files or folders.") }
        } catch { errorMessage = "\(error)"; return false }
        busy = label
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        Task {
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            let result = await MediaLoader.run { Result { try read(staging) } }
            busy = nil
            do {
                let report = try result.get()
                if !report.staged.isEmpty {
                    revealDrafts(report.staged)
                    if report.staged.contains(where: { $0.compatibility == .uncommon }) {
                        notice = "Some files use uncommon formats. You can convert them in Staging."
                        noticeAction = .staging
                    }
                    if section == .staging && openStaged == nil && detailStack.isEmpty { then?(report.staged) }
                }
                if !report.skipped.isEmpty {
                    let examples = report.skipped.prefix(4).map { url, reason in
                        "\(url.lastPathComponent) — \(reason)"
                    }
                    errorMessage = (["Skipped \(plural(report.skipped.count, "file"))."] + examples).joined(separator: "\n")
                } else if report.staged.isEmpty {
                    errorMessage = "No supported files or messages were found."
                }
            } catch {
                reloadStaging()
                errorMessage = "\(error)"
            }
        }
        return true
    }

    @discardableResult
    func updateStaged(_ item: StagedItem) -> Bool {
        guard let staging else { return false }
        do {
            guard try staging.update(item) else { throw CollectionError("The draft is no longer available.") }
            reloadStaging()
            return true
        } catch { errorMessage = "\(error)"; return false }
    }

    /// A staged picture or video's thumbnail (kept in memory only; the file may never be committed).
    func loadStagedThumbnail(_ item: StagedItem) async -> PlatformImage? {
        guard [.image, .gif, .video].contains(item.kind), let url = stagedFileURL(item) else { return nil }
        let analyzer = analyzer, kind = item.kind
        return await loader.image("staged:" + item.sha256) {
            (try? analyzer.thumbnail(url, kind: kind)).flatMap { $0 }.flatMap { PlatformImage(data: $0) }
        }
    }

    func duplicates(of item: StagedItem) -> [DuplicateHit] { (try? staging?.duplicates(of: item)) ?? [] }

    func stagedFileURL(_ item: StagedItem) -> URL? { staging?.fileURL(item) }

    /// Commits in the background; the item leaves the list at once, so reviewing never waits on a commit.
    func commit(_ draft: StagedItem) {
        guard busy == nil, let staging, !committing.contains(draft.id),
              let item = saveStagedEditor(draft) else { return }
        committing.insert(item.id)
        if openStaged == item.id {
            openStaged = (stagedNeighbor(of: item.id, 1) ?? stagedNeighbor(of: item.id, -1))?.id
        }
        stagedItems.removeAll { $0.id == item.id }
        if stagingEditor?.id == item.id { stagingEditor = nil }
        pruneStagingSelection()
        if item.willConvert { busy = "Converting \(item.formatLabel) → \(item.popularTarget?.label ?? "")…" }
        Task {
            let result = await MediaLoader.run { Result { try staging.commit(item.id) } }
            guard self.staging === staging else { return }
            committing.remove(item.id)
            if item.willConvert { busy = nil }
            if case .failure(let e) = result { errorMessage = "\(e)" }
            reloadAll()
        }
    }

    #if DEBUG
    /// Debug-only (`-selfTestDir <folder>`): exercises the media pipeline on this device — probe, frame,
    /// popular conversion for every file in the folder, twice (the second pass proves in-process ffmpeg
    /// runs again cleanly) — writes `<folder>/selftest-<platform>.txt`, then stages the files.
    func runMediaSelfTest(_ dir: URL) {
        let analyzer = analyzer
        let staging = staging
        Task.detached(priority: .userInitiated) {
            var lines: [String] = []
            let t = analyzer.platform.transcoder
            lines.append("transcoder: \(t.map { String(describing: type(of: $0)) } ?? "none")")
            if let f = t as? FFmpegTranscoder { lines.append("runner: \(type(of: f.runner)), encoders: \(f.encoders.count), has h264_videotoolbox: \(f.encoders.contains("h264_videotoolbox")), libmp3lame: \(f.encoders.contains("libmp3lame")), libvpx-vp9: \(f.encoders.contains("libvpx-vp9"))") }
            let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { MediaType.detect(url: $0) != nil }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for pass in 1...2 {
                for f in files {
                    let kind = MediaType.detect(url: f)!.kind
                    let start = Date()
                    var parts = ["pass \(pass) \(f.lastPathComponent):"]
                    let info = analyzer.analyze(f, kind: kind)
                    parts.append("codecs=\(info.codecs ?? "-") size=\(info.width ?? 0)x\(info.height ?? 0) dur=\(info.durationMs ?? 0) phash=\(info.phash != nil)")
                    parts.append("thumb=\((try? analyzer.thumbnail(f, kind: kind)).flatMap { $0 }.map { "\($0.count)B" } ?? "none")")
                    if FormatPolicy.compatibility(kind: kind, ext: f.pathExtension, codecs: info.codecs) == .uncommon,
                       let target = FormatPolicy.popularTarget(kind: kind, ext: f.pathExtension, codecs: info.codecs) {
                        do {
                            let out = try analyzer.converter.convertToTemporary(f, kind: kind, to: target)
                            let probe = try? t?.probe(out)
                            parts.append("→ \(target.label): \(probe?.codecs ?? "?")")
                            try? FileManager.default.removeItem(at: out.deletingLastPathComponent())
                        } catch { parts.append("→ \(target.label) FAILED: \(error)") }
                    }
                    parts.append(String(format: "%.2fs", Date().timeIntervalSince(start)))
                    lines.append(parts.joined(separator: " "))
                }
            }
            #if os(iOS)
            let platformName = "ios"
            #else
            let platformName = "macos"
            #endif
            try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("selftest-\(platformName).txt"), atomically: true, encoding: .utf8)
            if let staging { for f in files { _ = try? staging.add(file: f, source: "selftest") } }
            await MainActor.run { self.reloadStaging() }
        }
    }
    #endif

    // MARK: - Formats

    var canConvert: Bool { platform.transcoder != nil }

    func formats(of id: MemeID) -> (primary: Asset?, original: Asset?) {
        (try? collection?.formats(of: id)) ?? (nil, nil)
    }

    /// Store a meme that only exists in an uncommon format in its popular format too.
    func convertMeme(_ id: MemeID, keepOriginal: Bool, done: @escaping @MainActor () -> Void = {}) {
        guard busy == nil, let c = collection, let p = formats(of: id).primary, let meme = meme(id),
              let target = FormatPolicy.popularTarget(kind: meme.kind, ext: p.ext, codecs: p.codecs) else { return }
        busy = "Converting \(p.formatLabel) → \(target.label)…"
        let analyzer = analyzer
        Task.detached {
            let result = Result { try c.convertMeme(id, keepOriginal: keepOriginal, analyzer: analyzer) }
            await MainActor.run {
                self.busy = nil
                if case .failure(let e) = result { self.errorMessage = "\(e)" }
                self.loader.forgetAll()
                self.aspectCache = [:]
                self.refreshOpenMedia(id)
                self.runSearch(reset: true)
                done()
            }
        }
    }

    enum Export: Sendable {
        case file(Asset)
        case convert(MemeID, MediaFormat)

        var ext: String {
            switch self {
            case .file(let asset): asset.ext.lowercased()
            case .convert(_, let format): format.ext
            }
        }

        func write(to url: URL, in collection: Collection, analyzer: MediaAnalyzer) throws {
            // The core can change the suffix or name a file inside a directory. Only the exact
            // file approved in the save panel may be replaced.
            guard url.isFileURL, !ext.isEmpty, url.pathExtension.lowercased() == ext else {
                throw CollectionError("Choose a filename ending in .\(ext).")
            }
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue {
                throw CollectionError("Choose a file instead of a folder.")
            }
            switch self {
            case .file(let asset): try collection.exportFile(asset, to: url)
            case .convert(let id, let format): try collection.export(id, as: .format(format), to: url, analyzer: analyzer)
            }
        }
    }

    /// Only temporary copies created here belong to the share sheet.
    var sharedExport: SharedFile?
    struct SharedFile: Identifiable, Sendable {
        let url: URL
        var id: String { url.path }

        init(name: String) throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID())", isDirectory: true)
            guard !name.contains("/"), !name.contains("\0"), !["", ".", ".."].contains(name) else {
                throw CollectionError("Invalid export name.")
            }
            url = dir.appendingPathComponent(name, isDirectory: false)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }

        func remove() {
            unlink(url.path)
            rmdir(url.deletingLastPathComponent().path)   // only if empty
        }
    }

    func export(_ item: Export, to url: URL, sharing file: SharedFile? = nil) {
        guard let c = collection, busy == nil else {
            file?.remove()
            errorMessage = "Export is unavailable right now."
            return
        }
        if case .convert(_, let format) = item { busy = "Exporting as \(format.label)…" } else { busy = "Exporting…" }
        let analyzer = analyzer
        Task {
            let result = await MediaLoader.run { Result { try item.write(to: url, in: c, analyzer: analyzer) } }
            busy = nil
            switch result {
            case .success:
                if let file { sharedExport = file } else { notice = "Exported \(url.lastPathComponent)"; noticeAction = nil }
            case .failure(let error):
                file?.remove()
                errorMessage = "\(error)"
            }
        }
    }

    /// Whether AVFoundation can play this file as is. Anything else is played from a converted preview.
    nonisolated static func avPlayable(_ a: Asset) -> Bool { avPlayable(ext: a.ext, codecs: a.codecs) }

    nonisolated static func avPlayable(ext: String, codecs: String?) -> Bool {
        let ext = ext.lowercased()
        guard ["mp4", "m4v", "mov", "mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus"].contains(ext) else { return false }
        guard let p = MediaProbe(codecs: codecs) else { return true }   // not probed: trust the container
        let videoOK: Set<String> = ["h264", "hevc", "mpeg4", "prores", "mjpeg"]
        if let v = p.video, !videoOK.contains(v) && !(v == "av1" && hardwareAV1) { return ["mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus"].contains(ext) }
        return true
    }
    nonisolated static let hardwareAV1: Bool = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    func previewURL(_ a: Asset) -> URL? { collection?.thumbsURL.appendingPathComponent("previews/\(a.sha256).mp4") }

    /// A URL the player can open for this video: the file itself, or its cached H.264 preview.
    /// nil while the preview doesn't exist yet — call `requestPreview` (e.g. from `.task`).
    func playableURL(for a: Asset) -> URL? {
        guard let file = fileURL(a) else { return nil }
        if Self.avPlayable(a) { return file }
        guard let preview = previewURL(a), !previewsInFlight.contains(preview),
              FileManager.default.fileExists(atPath: preview.path) else { return nil }
        return preview
    }

    /// Starts making the playable preview of a video the system player can't open (no-op otherwise).
    func requestPreview(_ a: Asset) {
        guard !Self.avPlayable(a), let file = fileURL(a), let preview = previewURL(a),
              !FileManager.default.fileExists(atPath: preview.path) else { return }
        makePreview(a, from: file, to: preview)
    }

    private func makePreview(_ a: Asset, from file: URL, to preview: URL) {
        guard canConvert, previewsInFlight.insert(preview).inserted else { return }
        failedPreviews.remove(preview)
        let converter = analyzer.converter
        Task {
            let ok = await MediaLoader.run {
                let dir = preview.deletingLastPathComponent()
                let tmp = dir.appendingPathComponent("\(UUID()).part.mp4")
                defer { try? FileManager.default.removeItem(at: tmp) }
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try converter.convert(file, kind: .video, to: .mp4H264, dest: tmp)
                    try FileManager.default.moveItem(at: tmp, to: preview)
                    return true
                } catch { return FileManager.default.fileExists(atPath: preview.path) }
            }
            previewsInFlight.remove(preview)
            if !ok, preview == previewURL(a) { failedPreviews.insert(preview) }
        }
    }

    func discard(_ item: StagedItem) { discard([item]) }

    /// What Staging shows now: the chosen kind, matching the filter words, in list order.
    var shownStaged: [StagedItem] {
        _ = stagedItems
        if let c = shownStagedCache, c.kind == stagingKind, c.filter == stagingFilter { return c.items }
        let items = Self.matching(stagingKind.map { k in stagedItems.filter { $0.kind == k } } ?? stagedItems, stagingFilter)
        shownStagedCache = (stagingKind, stagingFilter, items)
        return items
    }

    /// Words to find in the text, tags, file name or tweet author (all of them, any case).
    nonisolated static func matching(_ items: [StagedItem], _ filter: String) -> [StagedItem] {
        let words = filter.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return items }
        return items.filter { i in
            var hay = [i.textVerbatim, i.textExact, i.originalName, i.context].compactMap { $0 }.joined(separator: " ")
            hay += " " + (i.userTags + i.suggestedTags).joined(separator: " ")
            if case .tweet(let p) = i.payload { hay += " @\(p.handle) \(p.authorName)" }
            hay = hay.lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    /// The shown staged item `delta` places from `id`.
    func stagedNeighbor(of id: String, _ delta: Int) -> StagedItem? {
        let shown = shownStaged
        guard let i = shown.firstIndex(where: { $0.id == id }), shown.indices.contains(i + delta) else { return nil }
        return shown[i + delta]
    }

    /// Commit or discard the open item and go straight on to the next one (or back to the grid at the end).
    func commitAndAdvance(_ item: StagedItem) {
        guard openStaged == item.id, detailStack.isEmpty else { return }
        commit(item)
    }
    func discardAndAdvance(_ item: StagedItem) {
        guard openStaged == item.id, detailStack.isEmpty else { return }
        let next = (stagedNeighbor(of: item.id, 1) ?? stagedNeighbor(of: item.id, -1))?.id
        if discard([item]) { openStaged = next }
    }

    // MARK: - Duplicates

    @ObservationIgnored private var scannedFiles: [MemeID: String] = [:]
    private(set) var containments: [ContainmentVM] = []

    func scanDuplicates() {
        guard let c = collection, busy == nil else { return }
        busy = "Scanning…"
        let images = platform.images
        Task {
            let result = await MediaLoader.run {
                Result {
                    // A post's ID survives replacing its file. Keep the identity the scan started with.
                    let files = try c.db.query("""
                        SELECT a.meme_id, a.sha256 FROM asset a JOIN meme m ON m.id = a.meme_id
                        WHERE a.role = 'primary' AND m.deleted_at IS NULL GROUP BY a.meme_id HAVING count(*) = 1
                        """, []) { (MemeID($0.string(0)), $0.string(1)) }
                    let clusters = try DuplicateScanner(collection: c).clusters()
                    let scanner = ContainmentScanner(collection: c) { url in
                        (try? images.decode(url, maxSide: 512)).map { GrayImage($0) }
                    }
                    let crops: [ContainmentVM] = try scanner.scan().compactMap { r in
                        guard let a = try c.memes.get(r.container), let b = try c.memes.get(r.contained),
                              a.deletedAt == nil, b.deletedAt == nil else { return nil }
                        return ContainmentVM(container: a, contained: b, inliers: r.inliers)
                    }
                    let ids = Set(clusters.flatMap(\.members) + crops.flatMap { [$0.container.id, $0.contained.id] })
                    return (clusters, crops, Dictionary(uniqueKeysWithValues: files.filter { ids.contains($0.0) }))
                }
            }
            guard self.collection === c else { return }
            busy = nil
            do { (duplicateClusters, containments, scannedFiles) = try result.get() }
            catch { errorMessage = "\(error)" }
        }
    }

    private func reviewDuplicates(_ ids: [MemeID], current: Bool, removing removed: [MemeID] = [],
                                  action: (Collection) throws -> String?) {
        guard let c = collection, busy == nil else { return }
        let stale = CollectionError("These posts have changed or are unavailable. Scan the collection again.")
        guard current else { errorMessage = stale.description; return }
        do {
            let summary = try c.db.transaction { () -> String? in
                for id in ids {
                    guard let meme = try c.memes.get(id), meme.deletedAt == nil,
                          let file = try c.memes.primaryAsset(of: id), scannedFiles[id] == file.sha256,
                          c.media.exists(sha256: file.sha256, ext: file.ext) else { throw stale }
                }
                return try action(c)
            }
            let gone = Set(removed)
            duplicateClusters.removeAll { $0.members == ids || !gone.isDisjoint(with: $0.members) }
            containments.removeAll {
                [$0.container.id, $0.contained.id] == ids || gone.contains($0.container.id) || gone.contains($0.contained.id)
            }
            if let summary {
                if !gone.isEmpty { reloadPosts() }
                if let selection, gone.contains(selection) { self.selection = nil }
                showUndo(summary)
            }
        } catch { errorMessage = "\(error)" }
    }

    func markContains(_ vm: ContainmentVM, deleteCrop: Bool = false) {
        let a = vm.container.id, b = vm.contained.id
        reviewDuplicates([a, b], current: containments.contains { $0.id == vm.id }, removing: deleteCrop ? [b] : []) {
            if deleteCrop { return try $0.deleteDuplicates([b], keeping: a, kind: .contains) }
            try $0.memes.addRelation(Relation(from: a, to: b, kind: .contains))
            return nil
        }
    }

    func deleteCrop(_ vm: ContainmentVM) { markContains(vm, deleteCrop: true) }

    func dismissContainment(_ vm: ContainmentVM) {
        let a = vm.container.id, b = vm.contained.id
        reviewDuplicates([a, b], current: containments.contains { $0.id == vm.id }) {
            try DuplicateScanner(collection: $0).dismiss(a, b)
            return nil
        }
    }

    func keep(_ id: MemeID, in cluster: DuplicateCluster) {
        let others = cluster.members.filter { $0 != id }
        reviewDuplicates(cluster.members, current: cluster.members.contains(id) && duplicateClusters.contains(cluster), removing: others) { c in
            try c.deleteDuplicates(others, keeping: id)
        }
    }

    func markVariants(_ cluster: DuplicateCluster) {
        reviewDuplicates(cluster.members, current: duplicateClusters.contains(cluster)) {
            try DuplicateScanner(collection: $0).markVariants(cluster, memes: $0.memes)
            return nil
        }
    }

    func dismiss(_ cluster: DuplicateCluster) {
        reviewDuplicates(cluster.members, current: duplicateClusters.contains(cluster)) {
            try DuplicateScanner(collection: $0).dismiss(cluster)
            return nil
        }
    }

    // MARK: - Tags

    /// Reload the tag index into the model. Called on collection open and after any tag mutation,
    /// so views read `library.tags` directly and never flash a stale/empty count.
    private func reloadTags() {
        do {
            tags = try collection?.tags.index() ?? []
            // Reply and quote context lives inside its parent, outside the default gallery.
            memeCount = query.isEmpty ? resultCount : try collection?.search.count(Query()) ?? 0
        } catch {
            tags = []; memeCount = 0
            errorMessage = "\(error)"
        }
        suggestionsByUsage = tags.filter { $0.usage > 0 }.flatMap(\.suggestions).sorted {
            $0.usage == $1.usage ? $0.text < $1.text : $0.usage > $1.usage
        }
    }

    func addAlias(_ alias: String, to tag: Tag) {
        do { try collection?.tags.addAlias(alias, to: tag); reloadPosts() } catch { errorMessage = "\(error)" }
    }

    func removeAlias(_ alias: String) {
        do { try collection?.tags.removeAlias(alias); reloadPosts() } catch { errorMessage = "\(error)" }
    }

    func merge(_ source: Tag, into target: Tag) {
        do { try collection?.tags.merge(source, into: target); reloadPosts() } catch { errorMessage = "\(error)" }
    }
}

/// A detected crop: `container` (the larger image) holds `contained` (the crop) as a sub-region.
struct ContainmentVM: Identifiable {
    let container: Meme; let contained: Meme; let inliers: Int
    var id: String { container.id.rawValue + "|" + contained.id.rawValue }
}

/// One restorable item in the undo history, with its (soft-deleted) meme for a preview.
struct UndoEntryVM: Identifiable {
    let entry: UndoLog.Entry
    let meme: Meme?
    let draft: StagedItem?
    let tags: [String]?
    var id: Int64 { entry.id }
}

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
extension Image { init(platform: PlatformImage) { self.init(nsImage: platform) } }
#else
import UIKit
typealias PlatformImage = UIImage
extension Image { init(platform: PlatformImage) { self.init(uiImage: platform) } }
#endif


/// Last progress seen by a background import (read once it ends).
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: XImporter.Progress?
    var value: XImporter.Progress? { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

private func megabytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func xImportLabel(_ name: String, _ p: XImporter.Progress) -> String {
    if let until = p.waitingUntil {
        return "x.com asked to slow down — continuing at \(until.formatted(date: .omitted, time: .shortened)) (\(p.staged) \(name) saved so far)"
    }
    return "Importing x.com \(name): \(p.staged) staged with \(p.chain) tweets of their threads, \(p.skipped) already here, \(megabytes(p.bytes))"
}

private func xImportSummary(_ name: String, _ p: XImporter.Progress, stopped: Bool) -> String {
    var s = stopped ? "Stopped: \(p.staged) \(name) staged; import again to continue."
                    : p.caughtUp && p.staged == 0 ? "No new \(name) — already up to date."
                    : "Staged \(p.staged) \(name) with \(p.chain) tweets of their threads (\(megabytes(p.bytes)))" + (p.skipped > 0 ? "; \(p.skipped) were already here." : ".")
    if p.chainMissing > 0 { s += " \(p.chainMissing) thread tweets are gone from x.com." }
    if p.mediaMissing > 0 { s += " \(p.mediaMissing) without some media (download failed)." }
    return s
}
