import SwiftUI
import MemebooruCore

struct GalleryView: View {
    @Environment(Library.self) private var library

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    PageHeader(title: library.query.isEmpty ? "Posts" : "Search", subtitle: subtitle) {
                        if !library.query.isEmpty { GlassButton(title: "Clear search", symbol: "xmark") { library.query = "" } }
                    }
                    if library.results.isEmpty {
                        EmptyState(icon: library.query.isEmpty ? "photo.on.rectangle.angled" : "magnifyingglass",
                                   title: library.query.isEmpty ? "No posts yet" : "Nothing found",
                                   subtitle: library.query.isEmpty ? "Drop files anywhere in the window, or use Add in the header."
                                                                   : "No posts match this search. Try fewer or different tags.")
                    } else {
                        GalleryGrid(width: geo.size.width) { box in
                            ForEach(library.results, id: \.id) { m in
                                GalleryCell(meme: m, box: box)
                                    .onAppear { library.loadMoreIfNeeded(currentID: m.id) }
                            }
                        }
                    }
                }
                .pageInsets()
            }
        }
        .pageBackground()
    }

    private var subtitle: String {
        let n = "\(library.results.count)\(library.nextCursor != nil ? "+" : "")"
        return library.query.isEmpty ? "\(n) in \(library.name)" : "\(n) results for “\(library.query.trimmingCharacters(in: .whitespaces))”"
    }
}

/// Both collections use the same inset, columns and thumbnail bounds.
struct GalleryGrid<Content: View>: View {
    @Environment(\.archiveLayout) private var layout
    @Environment(\.zoom) private var zoom
    let width: CGFloat
    @ViewBuilder let content: (CGSize) -> Content

    var body: some View {
        let grid = layout.grid(pageWidth: width, zoom: zoom)
        let column = GridItem(.flexible(minimum: 0), spacing: layout.columnGap, alignment: .top)
        LazyVGrid(columns: Array(repeating: column, count: grid.columns), spacing: layout.rowGap) {
            content(grid.box)
        }
    }
}

struct GalleryCell: View {
    @Environment(Library.self) private var library
    let meme: Meme
    let box: CGSize
    @State private var hovered = false

    var body: some View {
        Button { library.openDetail(meme.id) } label: {
            ThumbCell(meme: meme, size: fitted(in: box), hover: hovered)
                .frame(width: box.width, height: box.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).linkPointer()
        .accessibilityIdentifier("postCell")
        .accessibilityLabel(title)
        .accessibilityValue(meme.kind.categoryName)
        .contextMenu {
            Button("Show \(meme.kind.categoryName)") { library.search(tag: meme.kind.kindTag) }
            Button("Delete", role: .destructive) { library.delete(meme.id) }
        }
        .onHover { hovered = $0 }
    }

    /// Thumbnail size: fit the meme's aspect inside the box. Cards (text/audio/tweet) use a fixed shape.
    private func fitted(in box: CGSize) -> CGSize {
        switch meme.kind {
        case .text, .article, .audio: return CGSize(width: min(box.width, box.height * 1.2), height: box.height * 0.84)
        case .tweet: return library.mediaOnlyAspect(meme).map { StagedArt.fit($0, in: box) } ?? box
        default: return StagedArt.fit(library.aspect(for: meme), in: box)
        }
    }

    /// Posts have no titles, so borrow the most telling thing they do have.
    private var title: String {
        switch meme.kind {
        case .tweet:
            if case .tweet(let p) = meme.payload, !p.handle.isEmpty { return "@" + p.handle }
        default: break   // text posts show their words in the thumb — the title shouldn't repeat them
        }
        let general = library.tags(of: meme.id).filter { $0.kind == .normal }.prefix(3).map(\.name)
        if !general.isEmpty { return general.joined(separator: " ") }
        if let n = library.primaryAsset(of: meme.id)?.originalName { return (n as NSString).deletingPathExtension }
        return meme.kind.categoryName
    }
}

extension MemeKind {
    /// The auto meta-tag every post of this kind carries.
    var kindTag: String { self == .image ? "picture" : rawValue }
}
