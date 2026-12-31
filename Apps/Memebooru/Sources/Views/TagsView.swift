import SwiftUI
import MemebooruCore

/// Tag index like a booru's tag list: name, count, kind, aliases — one table in a box.
/// Reads `library.tags` (loaded in the model) so the count is right on the first frame — no 0→N flash.
struct TagsView: View {
    @Environment(Library.self) private var library
    @Environment(\.compactLayout) private var compact
    @State private var filter = ""
    @State private var includeDeleted = false
    @State private var aliasInput: [Int64: String] = [:]

    private var visible: [TagIndexEntry] {
        library.tags
            .filter { includeDeleted || !$0.isDead }   // hide tags used only by deleted memes unless asked
            .filter { filter.isEmpty || $0.tag.name.contains(filter) || $0.aliases.contains { $0.contains(filter) } }
            .sorted { (count($0), $1.tag.name) > (count($1), $0.tag.name) }
    }
    private func count(_ r: TagIndexEntry) -> Int { includeDeleted ? r.usageAll : r.usage }

    var body: some View {
        PageColumn {
            PageHeader(title: "Tags", subtitle: plural(visible.count, "tag")) {
                MBToggle(isOn: $includeDeleted, label: "Include deleted")
                    .frame(minHeight: Space.control)
                    .help("Count uses on deleted posts, and show tags that only exist on deleted posts")
                SteadyTextField(text: $filter, placeholder: "Filter tags", size: 12)
                    .fieldChrome().frame(width: 200)
            }
            if visible.isEmpty {
                EmptyState(icon: "tag", title: filter.isEmpty ? "No tags yet" : "No matching tags",
                           subtitle: filter.isEmpty ? "Tags appear here once posts are tagged." : "Nothing matches “\(filter)”.")
            } else {
                Grid(alignment: .leading, horizontalSpacing: compact ? Space.m : Space.xl, verticalSpacing: 0) {
                    GridRow {
                        head("Tag"); head("Posts"); head("Kind")
                        if !compact { head("Aliases").frame(maxWidth: .infinity, alignment: .leading) }
                    }
                    .padding(.bottom, Space.s)
                    GridRow { Rule().gridCellColumns(compact ? 3 : 4) }
                    ForEach(visible) { r in
                        GridRow(alignment: .firstTextBaseline) {
                            Button { library.search(tag: r.tag.name) } label: {
                                Text(r.tag.name).zfont(12, .bold).foregroundStyle(Theme.tagColor(r.tag.kind))
                                    .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                                    .frame(maxWidth: compact ? .infinity : nil, alignment: .leading)
                            }
                            .buttonStyle(.plain).linkPointer().help(r.tag.name)
                            Text("\(count(r))").zfont(12).monospacedDigit().foregroundStyle(r.isDead ? Theme.danger : Theme.text)
                            LinkText(text: Theme.kindName(r.tag.kind), color: Theme.muted, size: 12) { library.setTagKind(r.tag, r.tag.kind == .meta ? .normal : .meta) }
                                .help("Click to switch between General and Meta")
                            if !compact { aliases(r) }
                        }
                        .padding(.vertical, Space.s)
                        if compact {
                            GridRow { aliases(r).gridCellColumns(3).padding(.bottom, Space.s) }
                        }
                        GridRow { Theme.rule.opacity(0.6).frame(height: 1).gridCellColumns(compact ? 3 : 4) }
                    }
                }
                .card(compact ? Space.m : Space.l)
            }
        }
    }

    private func head(_ t: String) -> some View { Text(t).zfont(11, .bold).foregroundStyle(Theme.muted) }

    private func aliases(_ r: TagIndexEntry) -> some View {
        FlowLayout(spacing: Space.s) {
            ForEach(r.aliases, id: \.self) { a in
                HStack(spacing: Space.xs) {
                    Text(a).zfont(12).foregroundStyle(Theme.text)
                    LinkText(text: "×", color: Theme.faint, size: 12) { library.removeAlias(a) }
                        .accessibilityLabel("Remove alias \(a)")
                }.tagChip()
            }
            SteadyTextField(text: Binding(get: { aliasInput[r.tag.id] ?? "" }, set: { aliasInput[r.tag.id] = $0 }),
                            placeholder: "+ alias", size: 12,
                            onSubmit: { if let a = aliasInput[r.tag.id], !a.isEmpty { library.addAlias(a, to: r.tag); aliasInput[r.tag.id] = nil } })
                .accessibilityLabel("Add alias for \(r.tag.name)")
                .frame(width: 112)
        }
    }
}
