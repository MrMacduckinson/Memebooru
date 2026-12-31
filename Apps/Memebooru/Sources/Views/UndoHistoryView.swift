import SwiftUI
import MemebooruCore

/// Expand an action to review its drafts or posts and undo individual changes.
struct UndoHistoryView: View {
    @Environment(Library.self) private var library

    var body: some View {
        PageColumn {
            PageHeader(title: "History", subtitle: plural(library.undoBatches.count, "action")) { EmptyView() }
            if library.undoBatches.isEmpty {
                EmptyState(icon: "clock.arrow.circlepath", title: "No history yet",
                           subtitle: "Review tag changes, commits and deletions here, even after a restart.")
            }
            ForEach(library.undoBatches) { batch in
                UndoBatchRow(batch: batch)
            }
        }
        .id(library.collection?.url)
    }
}

private struct UndoBatchRow: View {
    @Environment(Library.self) private var library
    @Environment(\.zoom) private var zoom
    let batch: UndoLog.Batch
    @State private var expanded = false
    @State private var items: [UndoEntryVM] = []

    private var date: String {
        Date(timeIntervalSince1970: Double(batch.createdAt) / 1000).formatted(date: .abbreviated, time: .shortened)
    }
    private var restores: Bool { batch.kind == "delete" || batch.kind == "discard" }
    private var action: String {
        switch batch.kind {
        case "commit": "Undo commit"
        case "stage_tags": "Undo tags"
        default: restores ? "Restore all" : "Undo all"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            header
            if expanded {
                if items.isEmpty {
                    Text("No previewable items in this action.").zfont(12).foregroundStyle(Theme.muted)
                } else if batch.kind == "stage_tags" {
                    LazyVStack(spacing: Space.m) {
                        ForEach(items) { item in
                            Rule()
                            tagRow(item)
                        }
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104 * zoom, maximum: 104 * zoom), spacing: Space.l, alignment: .top)],
                              alignment: .leading, spacing: Space.l) {
                        ForEach(items) { item in itemCell(item) }
                    }
                }
            }
        }
        .card()
        .onChange(of: library.stagingVersion) { if expanded { reload() } }
    }

    private var header: some View {
        HStack(spacing: Space.m) {
            Button { expanded.toggle(); reload() } label: {
                HStack(spacing: Space.m) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Theme.muted).frame(width: 14)
                    VStack(alignment: .leading, spacing: Space.xs / 2) {
                        Text(batch.summary).zfont(13, .bold).foregroundStyle(Theme.link).lineLimit(2)
                        Text(date).zfont(11).foregroundStyle(Theme.muted)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).linkPointer()
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("history.expand")
            if batch.undone {
                Text(restores ? "restored" : "undone").zfont(12).foregroundStyle(Theme.meta)
            } else {
                GlassButton(title: action, symbol: "arrow.uturn.backward") {
                    library.restoreUndoBatch(batch.id)
                }
                .disabled(!library.canUndo || batch.count == 0)
            }
        }
    }

    private func tagRow(_ item: UndoEntryVM) -> some View {
        let tags = (item.tags ?? []).joined(separator: "  ")
        return HStack(spacing: Space.m) {
            let box = CGSize(width: 56, height: 44)
            Group {
                if let draft = item.draft, [.image, .video, .gif].contains(draft.kind) {
                    StagedArt(item: draft, size: StagedArt.fitted(draft, in: box, library: library))
                } else {
                    Image(systemName: item.draft?.kind.symbol ?? "tag").foregroundStyle(Theme.muted)
                }
            }
            .frame(width: box.width, height: box.height).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(item.draft?.reviewTitle ?? "Draft unavailable").zfont(12, .bold).foregroundStyle(Theme.text)
                    .lineLimit(2).truncationMode(.middle)
                Text(tags).zfont(12).foregroundStyle(Theme.general).lineLimit(2).help(tags)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if batch.undone || item.entry.undone {
                Text("undone").zfont(11).foregroundStyle(Theme.meta)
                    .accessibilityIdentifier("history.tagUndone")
            } else if item.draft != nil {
                GlassButton(title: "Undo") { library.restoreUndoEntry(item.entry.id) }
                    .disabled(!library.canUndo)
                    .accessibilityLabel("Undo tags on \(item.draft?.reviewTitle ?? "draft")")
                    .accessibilityIdentifier("history.undoTags")
            }
        }
    }

    @ViewBuilder private func itemCell(_ item: UndoEntryVM) -> some View {
        let side = 104 * zoom
        VStack(alignment: .leading, spacing: Space.xs) {
            Group {
                if let m = item.meme {
                    Button { library.openDetail(m.id) } label: {
                        ThumbCell(meme: m, size: CGSize(width: side, height: side)).contentShape(Rectangle())
                    }.buttonStyle(.plain).linkPointer()
                } else {
                    LitCard(label: "ITEM") {
                        Image(systemName: "doc").font(.system(size: 20)).foregroundStyle(Theme.faint).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.thumbShadow()
                }
            }
            .frame(width: side, height: side)
            .opacity(item.entry.undone ? 0.4 : 1)
            .padding(.bottom, Space.xs)

            Text(name(item)).zfont(11).foregroundStyle(Theme.text).lineLimit(1).frame(width: side, alignment: .leading)

            let restore = ["delete_meme", "delete_duplicate", "stage_removed"].contains(item.entry.op)
            if batch.undone || item.entry.undone {
                Text(restore ? "restored" : "undone").zfont(11).foregroundStyle(Theme.meta)
            } else {
                LinkText(text: restore ? "Restore" : "Undo", size: 11, weight: .bold) {
                    library.restoreUndoEntry(item.entry.id)
                }
                .disabled(!library.canUndo || batch.count == 0)
            }
        }
    }

    private func name(_ item: UndoEntryVM) -> String {
        if let m = item.meme {
            if let a = library.primaryAsset(of: m.id), let n = a.originalName { return n }
            if let t = m.textExact ?? m.textVerbatim, !t.isEmpty { return String(t.prefix(24)) }
            return m.kind.rawValue
        }
        return item.entry.op == "stage_removed" ? "staged item" : "item"
    }

    private func reload() { items = expanded ? library.undoEntries(of: batch.id) : [] }
}
