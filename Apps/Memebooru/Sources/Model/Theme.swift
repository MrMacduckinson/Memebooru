import SwiftUI
import MemebooruCore

/// Native palette and metrics for the archive. Keep presentation out of the shared collection model.
enum Theme {
    static let background   = Color(hex: 0xCDDACA)
    static let sidebar      = Color(hex: 0xD7E2D4)
    static let surface      = Color(hex: 0xDFE8DB)
    static let surfaceSunk  = Color(hex: 0xDBE5D7)
    static let surfaceHover = Color(hex: 0xF6F9EE)
    static let paper        = Color(hex: 0xEDF3E9)
    static let field        = Color(hex: 0xFAFCF9)
    static let border       = Color(hex: 0x96A998)
    static let rule         = Color(hex: 0xAFBFAC)
    static let ruleLight    = Color(hex: 0xEFF6E8).opacity(0.67)
    static let highlight    = Color.white.opacity(0.6)
    static let softShadow   = Color(hex: 0x1D3124).opacity(0.26)

    static let headerTop    = Color(hex: 0x3C4E42)
    static let headerBottom = Color(hex: 0x536557)
    static let headerLine   = Color(hex: 0x293E30)
    static let headerText   = Color(hex: 0xE5EFDF)
    static let headerMuted  = Color(hex: 0xC9D6C6)
    static let headerAccent = Color(hex: 0xD8E845)
    static let headerHover  = Color(hex: 0xF3FF98)
    static let menu         = Color(hex: 0x27382B)

    static let text         = Color(hex: 0x293431)
    static let green        = Color(hex: 0x41564B)
    static let muted        = Color(hex: 0x4A5F54)
    static let faint        = Color(hex: 0x586E60)
    static let link         = Color(hex: 0x246079)
    static let linkHover    = Color(hex: 0x035B9B)
    static let selected     = Color(hex: 0x96411B)
    static let danger       = Color(hex: 0x963826)
    static let warnBackground = Color(hex: 0xF5E1C8)
    static let warnBorder     = Color(hex: 0xCBAD89)
    static let warnInk        = Color(hex: 0x7B3524)
    static let accent       = link

    static let buttonTop    = Color(hex: 0xF4F8EF)
    static let buttonBottom = Color(hex: 0xD4E0D1)
    static let buttonBorder = border
    static let buttonText   = Color(hex: 0x284B55)
    static let goTop        = Color(hex: 0xE9F88D)
    static let goBottom     = Color(hex: 0xB3CC4E)
    static let goBorder     = Color(hex: 0x829A37)
    static let goText       = Color(hex: 0x36441B)
    static let general      = link
    static let meta         = Color(hex: 0x495F27)
    static let tweetBackground = paper

    static func tagColor(_ kind: TagKind) -> Color { kind == .meta ? meta : general }
    static func kindName(_ kind: TagKind) -> String { kind == .meta ? "Meta" : "General" }

    // MARK: Type (Verdana body, Trebuchet display — the 2011 site's own families)
    static let bodyFamily = "Verdana"
    static let displayFamily = "Trebuchet MS"

    // MARK: Layout
    static let headerHeight: CGFloat = 48
    static let detailSidebarWidth: CGFloat = 300
    static let cardRadius: CGFloat = 4
    static let fieldMaxWidth: CGFloat = 640   // readable line length for inputs / prose
    static let zoomSteps: [CGFloat] = [0.75, 0.85, 0.92, 1.0, 1.1, 1.2, 1.35, 1.5, 1.7]
}

/// Spacing — 4pt base. Every gap in the app is one of these, chosen by what it separates:
///  xs  4  — a glyph and the thing it belongs to (tag ↔ ×, "in" ↔ category, row inner padding)
///  s   8  — items of one group: buttons in a row, heading ↔ its rule, lines of a key/value list
///  m   12 — rule ↔ the content it heads; elements inside a box
///  l   16 — padding inside every box; sibling boxes/rows; sidebar inset
///  xl  24 — desktop page gutters, gallery spacing
///  xxl 32 — between the two columns of a detail page; bottom of a scroll page
/// Plus two fixed metrics: `iconLabel` (icon ↔ its label) and `control` (height of every button/field).
enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
    static let iconLabel: CGFloat = 6
    static let control: CGFloat = 32
}

/// "1 group", "3 groups".
func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Interface zoom (⌘+ / ⌘−). Multiplies every explicit font size and the thumbnail size.
private struct ZoomKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
extension EnvironmentValues { var zoom: CGFloat { get { self[ZoomKey.self] } set { self[ZoomKey.self] = newValue } } }

/// One set of width breakpoints for the window, sidebar and both grids.
struct ArchiveLayout {
    let width: CGFloat
    var compact: Bool { width <= 750 }
    var drawer: Bool { width <= 850 }
    var sidebar: CGFloat { drawer ? min(280, max(0, width - 32)) : width <= 1210 ? 180 : 192 }
    var gutter: CGFloat {
        switch width {
        case ...370: 8
        case ...750: 12
        case ...850: 16
        case ...1210: 20
        default: 24
        }
    }
    var searchWidth: CGFloat { min(360, floor(width * (width <= 980 ? 0.32 : 0.28) / 4) * 4) }
    var columnGap: CGFloat { width <= 1210 ? 16 : 24 }
    var rowGap: CGFloat { compact ? 16 : width <= 1210 ? 20 : 24 }
    // The metadata card extends 12 pt beyond its content. Leave room for both edges.
    var detailInset: CGFloat { max(0, Space.l - gutter) }
    func detailWidth(zoom: CGFloat) -> CGFloat {
        let available = width - (drawer ? 0 : sidebar) - 2 * (gutter + detailInset)
        return min(Theme.detailSidebarWidth * min(zoom, 1.2), max(0, available))
    }
    var tileHeight: CGFloat { width <= 370 ? 108 : compact ? 120 : 128 }
    var minimumTileWidth: CGFloat {
        switch width {
        case ...750: 144
        case ...980: 152
        case ..<1650: 168
        default: 184
        }
    }

    /// Page width already excludes a pinned sidebar.
    func grid(pageWidth: CGFloat, zoom: CGFloat) -> (columns: Int, box: CGSize) {
        let available = max(0, pageWidth - 2 * gutter)
        let count = max(1, Int((available + columnGap) / (minimumTileWidth * zoom + columnGap)))
        let cell = (available - CGFloat(count - 1) * columnGap) / CGFloat(count)
        return (count, CGSize(width: cell.rounded(.down), height: tileHeight * zoom))
    }
}

extension EnvironmentValues {
    @Entry var archiveLayout = ArchiveLayout(width: 1280)
    var compactLayout: Bool { archiveLayout.compact }
}

extension View {
    /// Hand cursor on macOS (links, tags, thumbnails).
    func linkPointer() -> some View {
        #if os(macOS)
        return self.pointerStyle(.link)
        #else
        return self
        #endif
    }
    func pageBackground() -> some View { background(Theme.background.ignoresSafeArea()) }

    func card(_ padding: CGFloat = Space.l) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: Theme.cardRadius)
                    .fill(Theme.surface)
                    .shadow(color: Color(hex: 0x1F321B).opacity(0.15), radius: 2.5, y: 2)
            }
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Color(hex: 0x9AA998)))
            .topHighlight()
    }

    /// Use the gap around the existing side column without resizing the neighbor previews.
    func metadataPanel() -> some View {
        self.padding(.vertical, Space.m).background {
            RoundedRectangle(cornerRadius: Theme.cardRadius)
                .fill(Theme.surfaceSunk)
                .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.rule))
                .topHighlight()
                .shadow(color: Theme.softShadow, radius: 1, y: 1)
                .padding(.horizontal, -Space.m)
        }
    }

    func topHighlight(_ color: Color = Theme.highlight) -> some View {
        overlay(alignment: .top) {
            color.frame(height: 1).padding(.horizontal, Theme.cardRadius).padding(.top, 1)
                .allowsHitTesting(false)
        }
    }

    func thumbShadow(hover: Bool = false) -> some View {
        self.overlay {
            Rectangle().stroke(hover ? .white : Color(hex: 0x344C36).opacity(0.21), lineWidth: hover ? 2 : 1)
                .allowsHitTesting(false)
        }
        .compositingGroup()
        .shadow(color: hover ? Color(hex: 0x142115).opacity(0.6) : Color(hex: 0x172116).opacity(0.4),
                radius: 2, y: hover ? 1 : 2)
    }

    func fieldChrome(focused: Bool = false, height: CGFloat = Space.control, fill: Color = Theme.field) -> some View {
        self.padding(.horizontal, Space.s).padding(.vertical, Space.xs)
            .frame(minHeight: height)
            .background(RoundedRectangle(cornerRadius: Theme.cardRadius).fill(fill.shadow(.inner(color: Theme.softShadow, radius: 1, y: 1))))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(focused ? Theme.linkHover : Theme.border, lineWidth: focused ? 2 : 1))
    }

    func tagChip(hover: Bool = false) -> some View {
        self.padding(.horizontal, Space.s).frame(minHeight: 24)
            .background(hover ? Theme.surfaceHover : Color(hex: 0xE4ECDF), in: RoundedRectangle(cornerRadius: Theme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.rule))
    }
}

/// Zoom-aware font. Body text is Verdana; `display` switches to Trebuchet MS for headings.
struct ZFont: ViewModifier {
    @Environment(\.zoom) private var zoom
    let size: CGFloat; let weight: Font.Weight; let display: Bool
    func body(content: Content) -> some View {
        content.font(.custom(display ? Theme.displayFamily : Theme.bodyFamily, fixedSize: size * zoom).weight(weight))
    }
}
extension View {
    func zfont(_ size: CGFloat, _ weight: Font.Weight = .regular) -> some View { modifier(ZFont(size: size, weight: weight, display: false)) }
    /// Trebuchet heading.
    func dfont(_ size: CGFloat, _ weight: Font.Weight = .bold) -> some View {
        modifier(ZFont(size: size, weight: weight, display: true))
    }
}

/// Text that behaves like a hyperlink: teal, darker blue + underline on hover, hand cursor.
struct LinkText: View {
    let text: String
    var color: Color = Theme.link
    var size: CGFloat = 13
    var weight: Font.Weight = .regular
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Text(text).zfont(size, weight)
            .foregroundStyle(hover && color == Theme.link ? Theme.linkHover : color)
            .underline(hover).lineLimit(1).fixedSize()
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture(perform: action)
            .linkPointer()
            .accessibilityAddTraits(.isButton)          // a link to VoiceOver and UI tests, not plain text
            .accessibilityAction { action() }
    }
}

/// Sidebar and section heading.
struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text).zfont(14, .bold).foregroundStyle(Color(hex: 0x2D3D37))
            .frame(minHeight: 20)
            .shadow(color: .white.opacity(0.6), radius: 0, x: 0, y: 1)
    }
}

/// 1px rule with a 1px highlight under it — the site's section divider.
struct Rule: View {
    var body: some View {
        VStack(spacing: 0) { Theme.rule.frame(height: 1); Theme.ruleLight.frame(height: 1) }
    }
}

/// Labeled input.
struct Field: View {
    let title: String
    @Binding var text: String
    var lines: Int = 1
    var tint: Color = Theme.text     // tag fields color their text by kind
    var onCommit: () -> Void = {}
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).zfont(12, .bold).foregroundStyle(Theme.text)
            TextField("", text: $text, axis: .vertical).lineLimit(lines...).textFieldStyle(.plain).zfont(13)
                .focusedValue(\.editingText, true)
                .foregroundStyle(tint)
                .focused($focused)
                .fieldChrome(focused: focused)
                .onSubmit(onCommit)
        }
        .frame(maxWidth: Theme.fieldMaxWidth, alignment: .leading)
    }
}

/// Page title, count and actions share the same baseline across sections.
struct PageHeader<Trailing: View>: View {
    @Environment(\.compactLayout) private var compact
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: Trailing
    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.m) { titleRow; Spacer(minLength: 0); HStack(spacing: Space.s) { trailing } }
                VStack(alignment: .leading, spacing: Space.s) {
                    titleRow
                    FlowLayout(spacing: Space.s, lineSpacing: Space.s) { trailing }
                }
            }
            Rule()
        }
        .padding(.bottom, compact ? 0 : Space.xs)
    }

    private var titleRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: compact ? Space.s : Space.m) {
            Text(title).dfont(compact ? 20 : 24).foregroundStyle(Theme.text).lineLimit(1).fixedSize()
                .shadow(color: Color(hex: 0xF4FFF0), radius: 0, y: 1)
                .accessibilityIdentifier("pageTitle")
            if let subtitle {
                Text(subtitle).zfont(12).foregroundStyle(Theme.muted).lineLimit(1)
                    .accessibilityIdentifier("pageSubtitle")
            }
        }
        .frame(minHeight: compact ? 28 : 32)
    }
}

extension View {
    func pageInsets() -> some View { modifier(PageInsets()) }
}

private struct PageInsets: ViewModifier {
    @Environment(\.archiveLayout) private var layout
    func body(content: Content) -> some View {
        content.padding(.horizontal, layout.gutter)
            .padding(.top, layout.compact ? Space.m : Space.l)
            .padding(.bottom, Space.xxl)
    }
}

/// A titled block: label (+ optional trailing control), rule 8 below it, content 12 below
/// the rule. Used for every section on the post page so they all share one rhythm.
struct SectionBlock<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                SectionLabel(text: title)
                Spacer(minLength: Space.s)
                trailing
            }
            Rule().padding(.top, Space.s)
            VStack(alignment: .leading, spacing: Space.s) { content }.padding(.top, Space.m)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
extension SectionBlock where Trailing == EmptyView {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.trailing = EmptyView(); self.content = content()
    }
}

/// Scrolling main column for non-gallery pages.
struct PageColumn<Content: View>: View {
    var spacing: CGFloat = Space.l
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            // Lazy so pages with many heavy rows (Duplicates, History) only build what's on screen.
            LazyVStack(alignment: .leading, spacing: spacing) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .pageInsets()
        }
        .pageBackground()
    }
}

enum SoftKind { case normal, prominent, danger }

struct SoftButtonStyle: ButtonStyle {
    let kind: SoftKind
    var square = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.compactLayout) private var compact

    func makeBody(configuration: Configuration) -> some View {
        let size: CGFloat = compact ? (square ? 40 : 36) : Space.control
        configuration.label
            .padding(.horizontal, square ? 0 : Space.m)
            .frame(width: square ? size : nil)
            .frame(minHeight: size)
            .modifier(ArchiveButtonSurface(kind: kind, pressed: configuration.isPressed, enabled: enabled))
    }
}

private struct ArchiveButtonSurface: ViewModifier {
    let kind: SoftKind
    let pressed: Bool
    let enabled: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
        let hover = enabled && hovered
        let primary = kind == .prominent
        let top = primary ? (hover ? Color(hex: 0xF5FFA1) : Theme.goTop) : (hover ? Color(hex: 0xF9FFF3) : Theme.buttonTop)
        let bottom = primary ? (hover ? Color(hex: 0xC8E550) : Theme.goBottom) : (hover ? Color(hex: 0xDEE9D9) : Theme.buttonBottom)
        let border = primary ? (hover ? Color(hex: 0x768B31) : Theme.goBorder) : (hover ? Color(hex: 0x6D8576) : Theme.border)
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius)
        content
            .foregroundStyle(ink(hover))
            .shadow(color: Theme.highlight, radius: 0, y: 1)
            .background {
                shape.fill(LinearGradient(colors: pressed ? [bottom, top] : [top, bottom], startPoint: .top, endPoint: .bottom))
                    .shadow(color: Theme.ruleLight, radius: 0, y: 1)
            }
            .overlay(shape.strokeBorder(border))
            .topHighlight(pressed ? Theme.softShadow : Theme.highlight)
            .opacity(enabled ? 1 : 0.52)
            .contentShape(shape)
            .onHover { hovered = $0 }
    }

    private func ink(_ hover: Bool) -> Color {
        switch kind {
        case .normal:    return hover ? Theme.linkHover : Theme.buttonText
        case .prominent: return hover ? Color(hex: 0x253F21) : Theme.goText
        case .danger:    return Theme.danger
        }
    }
}

/// Text button that never wraps.
struct GlassButton: View {
    let title: String
    var symbol: String? = nil
    var prominent = false
    var tint: Color? = nil
    let action: () -> Void
    private var kind: SoftKind { tint == Theme.danger ? .danger : (prominent ? .prominent : .normal) }
    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                if let symbol { Image(systemName: symbol).font(.system(size: 14, weight: .medium)) }
                Text(title)
            }.zfont(12, kind == .prominent ? .bold : .regular).lineLimit(1).fixedSize()
        }
        .buttonStyle(SoftButtonStyle(kind: kind))
        .linkPointer()
    }
}

/// Icon (optionally + label) button.
struct GlassIconButton: View {
    let symbol: String
    var label: String? = nil
    var tint: Color? = nil
    let action: () -> Void
    private var kind: SoftKind { tint == Theme.danger ? .danger : .normal }
    var body: some View {
        Button(action: action) {
            if let label {
                HStack(spacing: Space.s) {
                    Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                    Text(label)
                }.zfont(12, kind == .prominent ? .bold : .regular).lineLimit(1).fixedSize()
            } else {
                Image(systemName: symbol).font(.system(size: 14, weight: .medium)).frame(height: 15)
            }
        }
        .buttonStyle(SoftButtonStyle(kind: kind, square: label == nil))
        .linkPointer()
    }
}
