import AppKit
import GlossNotes

/// Maps the editor's semantic `TextStyle`s onto the system font and colours, so light/dark mode
/// and Increase Contrast come from the system rather than our own palette. The
/// buffer is the raw markdown; these attributes are presentation only and never saved.
///
/// A class: `baseFont` caches the system fonts it resolves.
@MainActor final class NotesEditorTheme {
    /// Resolved fonts per role, before bold/italic traits.
    private var fonts: [TextStyle.FontRole: NSFont] = [:]

    /// The body text size (a setting); every other size scales with it.
    private(set) var bodySize: CGFloat

    init(bodySize: CGFloat = 16) {
        self.bodySize = bodySize
    }

    /// A new body size: the cached fonts go, and the caller restyles everything.
    func setBodySize(_ size: CGFloat) {
        bodySize = size
        fonts = [:]
    }

    /// How far a quote's lines sit in.
    static let quoteIndent: CGFloat = 18

    /// A subpage row's height, Notion-like: a body line with room above and below it (36 pt at 16).
    var rowHeight: CGFloat { (bodySize * 36 / 16).rounded() }

    /// Text that is kept but takes no room: no glyph to speak of, and no width.
    static let collapsedFont = NSFont.systemFont(ofSize: 0.1)

    /// Notion's type scale, relative to the body (16 pt by default): headings at 30, 24 and 20,
    /// code a little smaller than the text around it. The system's own text styles (13 pt body)
    /// read small for writing in.
    private func size(_ spec: TextStyle.FontRole) -> CGFloat {
        let points: CGFloat = switch spec {
        case .heading(1): 30
        case .heading(2): 24
        case .heading(3): 20
        case .body, .heading: 16
        case .monospaced: 14
        }
        return (bodySize * points / 16).rounded()
    }

    func baseFont(_ spec: TextStyle.FontRole) -> NSFont {
        if let cached = fonts[spec] { return cached }
        let font = switch spec {
        case .monospaced: NSFont.monospacedSystemFont(ofSize: size(spec), weight: .regular)
        case .body, .heading: NSFont.systemFont(ofSize: size(spec))
        }
        fonts[spec] = font
        return font
    }

    /// The attributes a run draws with (everything the style sets, nothing else).
    func attributes(for style: TextStyle) -> [NSAttributedString.Key: Any] {
        // Every run sets its colour: `setAttributes` replaces the whole attribute set, and an
        // attributed string with no foreground colour draws black, which vanishes in dark mode.
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NotesTextColors.primary]
        var font = baseFont(style.font ?? .body)
        if style.bold == true { font = Self.withTraits(font, .bold) }
        if style.italic == true { font = Self.withTraits(font, .italic) }
        // Always a font: a run without one draws in the text system's default (Helvetica 12),
        // which is why plain notes text and a subpage row's title (body font) differed in size.
        attributes[.font] = font

        switch style.color {
        case .text?: break
        case .secondary?: attributes[.foregroundColor] = NSColor.secondaryLabelColor
        case .tertiary?: attributes[.foregroundColor] = NSColor.tertiaryLabelColor
        // Links are muted, not blue (Notion's): grey that follows light and dark mode.
        case .link?: attributes[.foregroundColor] = NSColor.secondaryLabelColor
        case .accent?: attributes[.foregroundColor] = NSColor.controlAccentColor
        case .warning?: attributes[.foregroundColor] = NSColor.systemRed
        case nil: break
        }

        if style.strikethrough == true { attributes[.strikethroughStyle] = NSNumber(value: NSUnderlineStyle.single.rawValue) }
        switch style.underline {
        case .single?: attributes[.underlineStyle] = NSNumber(value: NSUnderlineStyle.single.rawValue)
        case .dotted?: attributes[.underlineStyle] = NSNumber(value: NSUnderlineStyle.single.union(.patternDot).rawValue)
        case .subtle?:
            attributes[.underlineStyle] = NSNumber(value: NSUnderlineStyle.single.rawValue)
            attributes[.underlineColor] = NSColor.tertiaryLabelColor
        case nil: break
        }

        if style.block != .row, style.block != .table {
            // Notion's line heights. The line comes from its block's font, not the run's, so inline
            // code keeps the paragraph's.
            let paragraph = NSMutableParagraphStyle()
            applyLineHeight(NotesTypography.lineRole(for: style), to: paragraph)
            if style.block == .quote {
                paragraph.headIndent = Self.quoteIndent
                paragraph.firstLineHeadIndent = Self.quoteIndent
            }
            attributes[.paragraphStyle] = paragraph
        }
        if style.block == .row {
            // A subpage row's line: one row tall, never wrapped. The row is a block, and a caret
            // only ever sits at its edges (`SubpageRows.caret`), so the hidden markdown takes no
            // room (a caret at the line's start is at the row's left edge) and the coordinator
            // pushes the line's end out to the right edge (`applyRowEdges`). A body line padded out
            // to the row's height, not a row-tall line: the caret is as tall as its line, and on a
            // row-tall one it was a size bigger than everywhere else.
            let paragraph = NSMutableParagraphStyle()
            applyLineHeight(.body, to: paragraph)
            // A little more of the padding above than below: a text line's leading sits above its
            // letters, so the line before a row ends low in its box and the line after starts low in
            // its own, and a row centred between them looked closer to the line above.
            let padding = max(rowHeight - paragraph.minimumLineHeight, 0) / 2
            let lowered = min((bodySize / 8).rounded(), padding.rounded(.down))
            paragraph.paragraphSpacingBefore = padding.rounded(.down) + lowered
            paragraph.paragraphSpacing = padding.rounded(.up) - lowered
            paragraph.lineBreakMode = .byClipping
            attributes[.paragraphStyle] = paragraph
            attributes[.font] = Self.collapsedFont
        }
        if style.block == .table {
            // A drawn table's line: never wrapped by its hidden markdown; the coordinator gives
            // it its band's height (`tableLineStyle`), which depends on the grid's layout.
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byClipping
            attributes[.paragraphStyle] = paragraph
        }
        if style.hidden == true { attributes[.foregroundColor] = NSColor.clear }
        if style.collapsed == true {
            // No glyph and no width, yet still characters: the caret and selection keep working,
            // and the cursor touching the element swaps this for the revealed style.
            attributes[.foregroundColor] = NSColor.clear
            attributes[.font] = Self.collapsedFont
        }
        return attributes
    }

    /// Gives a paragraph Notion's line height for a role.
    func applyLineHeight(_ role: TextStyle.FontRole, to paragraph: NSMutableParagraphStyle) {
        let height = CGFloat(NotesTypography.lineHeight(for: role, fontSize: Double(baseFont(role).pointSize)))
        paragraph.minimumLineHeight = height
        paragraph.maximumLineHeight = height
    }

    /// A list line's paragraph style: the marker at `firstLine`, wrapped lines at `head`, on a
    /// body line's height.
    func listLineStyle(_ indents: ListLayout.Indents) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        applyLineHeight(.body, to: paragraph)
        paragraph.firstLineHeadIndent = CGFloat(indents.firstLine)
        paragraph.headIndent = CGFloat(indents.head)
        return paragraph
    }

    /// A drawn table line's paragraph style: exactly `height` tall (its band of the grid), never wrapping.
    func tableLineStyle(height: CGFloat) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = height
        paragraph.maximumLineHeight = height
        paragraph.lineBreakMode = .byClipping
        return paragraph
    }

    /// `NSFontDescriptor.withSymbolicTraits` returns a new descriptor (not optional); the font
    /// from it is failable in principle.
    static func withTraits(_ font: NSFont, _ traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }
}

/// The notes' text colour, Notion's: a warm dark grey on light paper, 81% white on dark. With
/// Increase Contrast it's the system's full-strength text colour (the setting, not the
/// appearance's name: a probe found the high-contrast appearances resolving as plain aqua).
public enum NotesTextColors {
    public static let primary = NSColor(name: "gloss.notes.text") { appearance in
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { return NSColor.textColor }
        return appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.81)
            : NSColor(srgbRed: 55 / 255, green: 53 / 255, blue: 47 / 255, alpha: 1)
    }
}
