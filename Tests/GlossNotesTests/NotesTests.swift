import Foundation
import Testing
@testable import GlossNotes
import GlossCore
import GlossMarkdown
import GlossTestSupport

@Suite("notes styling")
struct NotesStylingTests {
    let target = LinkTargetID(GlossID(high: 0x7000, low: 1))
    let page = PageID(GlossID(high: 0x7000, low: 2))

    @Test("gloss links are classified by kind and status")
    func classification() {
        let source = "[a](gloss://passage/\(target)) [b](gloss://page/\(page)) [c](https://x.y)"
        let doc = MarkdownParser.standard.parse(source)
        let roles = { (styler: NotesStyler) in styler.spans(for: doc).map { doc.text[$0.range] + ":" + $0.role.rawValue } }
        #expect(roles(NotesStyler()).contains("a:passageLink"))
        #expect(roles(NotesStyler()).contains("b:pageLink"))
        #expect(!roles(NotesStyler()).contains { $0.hasPrefix("c:") && $0.contains("Link") && !$0.hasSuffix(":link") })
        let broken = roles(NotesStyler(statuses: [.passage(target): .missing, .page(page): .inTrash]))
        #expect(broken.contains("a:brokenLink"))
        #expect(broken.contains("b:trashedLink"))
        #expect(NotesStyler.glossLinks(in: doc) == [.passage(target), .page(page)])
    }

    @Test("subpage rows only cover block lines of child pages, with live titles")
    func rows() {
        let now = Date.testEpoch
        let doc = DocumentID(GlossID(high: 0x7000, low: 3))
        let child = Page(id: page, documentID: doc, parentID: PageID(GlossID(high: 0x7000, low: 4)), title: "renamed", body: "",
                         position: 1, createdAt: now, updatedAt: now)
        let other = PageID(GlossID(high: 0x7000, low: 5))
        let source = "[old label](gloss://page/\(page))\n[x](gloss://page/\(other))"
        let parsed = MarkdownParser.standard.parse(source)
        let rows = SubpageRows.rows(in: parsed, children: [child])
        #expect(rows.map(\.title) == ["renamed"])
        #expect(rows.first?.lineRange == parsed.text.lines[0])
        #expect(NotesStyler().spans(for: parsed, subpageRows: rows).contains { $0.role == NotesRole.subpageBlock })
        #expect(!FormatBar.shouldShow(selection: 1..<4, subpageRows: rows))
        #expect(FormatBar.shouldShow(selection: 55..<57, subpageRows: rows))
        #expect(!FormatBar.shouldShow(selection: 2..<2, subpageRows: rows))
    }
}

@Suite("slash commands")
struct SlashCommandTests {
    func trigger(_ marked: String) -> SlashTrigger? {
        let caret = marked.utf16.firstIndex(of: 0x7C).map { marked.utf16.distance(from: marked.utf16.startIndex, to: $0) }!
        let text = marked.replacingOccurrences(of: "|", with: "")
        return SlashTrigger.detect(in: MarkdownParser.standard.parse(text), caret: caret,
                                    excluding: MarkdownParser.standard.slashMenuExcludedKinds)
    }

    @Test("a caret past the end of the text finds nothing instead of trapping")
    func caretBeyondTheText() {
        let doc = MarkdownParser.standard.parse("ab")
        let excluded = MarkdownParser.standard.slashMenuExcludedKinds
        #expect(SlashTrigger.detect(in: doc, caret: 3, excluding: excluded) == nil)
        #expect(SlashTrigger.detect(in: doc, caret: 500, excluding: excluded) == nil)
        #expect(SlashTrigger.detect(in: MarkdownParser.standard.parse(""), caret: 1, excluding: excluded) == nil)
    }

    @Test("triggers start at a line start or after a space and stay out of code")
    func detection() {
        #expect(trigger("/pa|")?.query == "pa")
        #expect(trigger("text /|")?.query == "")
        #expect(trigger("text /h1|")?.range == 5..<8)
        #expect(trigger("a/b|") == nil)
        #expect(trigger("`/pa|`") == nil)
        #expect(trigger("```\n/pa|\n```") == nil)
        #expect(trigger("/" + String(repeating: "a", count: 30) + "|") == nil)
        #expect(trigger("no trigger|") == nil)
        // Not in a table's source (the notes dialect), where a block command would break it.
        let table = "| a | /pa |\n|---|---|"
        let excluded = MarkdownParser.notes.slashMenuExcludedKinds
        #expect(SlashTrigger.detect(in: MarkdownParser.notes.parse(table), caret: 9, excluding: excluded) == nil)
        #expect(excluded == [.codeBlock, .table])
        #expect(SlashTrigger.detect(in: MarkdownParser.notes.parse(table + "\n/pa"), caret: table.utf16.count + 4,
                                    excluding: excluded)?.query == "pa")
    }

    @Test("matching ranks exact, prefix, word, keyword, then fuzzy")
    func ranking() {
        let registry = SlashCommandRegistry.standard(pages: TestLibrary().services.pages)
        #expect(registry.matches("").count == 11)
        #expect(registry.matches("tab").first?.id == "table")
        #expect(registry.matches("page").first?.id == "page")
        #expect(registry.matches("h2").first?.id == "h2")
        #expect(registry.matches("list").map(\.id).prefix(2) == ["bullet", "numbered"])
        #expect(registry.matches("task").first?.id == "todo")
        #expect(registry.matches("bl").first?.id == "bullet")
        #expect(registry.matches("zzz").isEmpty)
    }

    @Test("formatting commands replace the trigger in one edit")
    func formatting() async throws {
        let lib = TestLibrary()
        let (_, root) = try await lib.book()
        let registry = SlashCommandRegistry.standard(pages: lib.services.pages)
        let source = "intro\n/to"
        let doc = MarkdownParser.standard.parse(source)
        let trig = try #require(SlashTrigger.detect(in: doc, caret: source.utf16.count,
                                                    excluding: MarkdownParser.standard.slashMenuExcludedKinds))
        let command = try #require(registry.matches(trig.query).first)
        let result = try await registry.run(command, trigger: trig, in: doc, page: root.id)
        let applied = EditResult(edits: [result.edit], selection: result.selection).apply(to: source)
        #expect(applied == "intro\n- [ ] ")
        #expect(result.selection == 12..<12)
    }

    @Test("/page creates a subpage, places its block line and opens it")
    func newPage() async throws {
        let lib = TestLibrary()
        let (_, root) = try await lib.book()
        let registry = SlashCommandRegistry.standard(pages: lib.services.pages)
        for source in ["/page", "some text /pa"] {
            let doc = MarkdownParser.standard.parse(source)
            let trig = try #require(SlashTrigger.detect(in: doc, caret: source.utf16.count,
                                                        excluding: MarkdownParser.standard.slashMenuExcludedKinds))
            let result = try await registry.run(registry.matches("page")[0], trigger: trig, in: doc, page: root.id)
            let child = try #require(result.openPage)
            let applied = EditResult(edits: [result.edit], selection: result.selection).apply(to: source)
            let line = "[untitled](gloss://page/\(child))"
            #expect(applied == (source == "/page" ? line : "some text \n" + line))
            #expect(try await lib.services.pages.page(child)?.parentID == root.id)
        }
    }

    @Test("minimal diffs keep shared prefixes and suffixes")
    func diff() {
        #expect(TextDiff.minimalEdit(from: "hello world", to: "hello brave world") == TextEdit(range: 6..<6, replacement: "brave "))
        #expect(TextDiff.minimalEdit(from: "same", to: "same") == nil)
        #expect(TextDiff.minimalEdit(from: "a🌙b", to: "a🌞b") == TextEdit(range: 1..<3, replacement: "🌞"))
    }
}

@Suite("format bar")
struct FormatBarTests {
    @Test("items are in the specified order with Apple Notes' shortcuts")
    func items() {
        #expect(FormatBar.items.map(\.id) == ["bold", "italic", "list", "quote", "code", "link"])
        #expect(FormatBar.items.map(\.shortcutLabel) == ["⌘B", "⌘I", "⇧⌘7", "⌘'", "⇧⌘M", "⇧⌘K"])
    }

    @Test("no format shortcut takes a system, standard-menu or gloss-reserved shortcut")
    func noReservedShortcuts() {
        let taken = FormatBar.items.map(\.shortcutLabel)
        #expect(Set(taken).isDisjoint(with: FormatBar.reservedShortcuts))
        #expect(Set(taken).count == taken.count)
    }

    @Test("active items reflect the selection")
    func active() {
        let doc = MarkdownParser.standard.parse("## **bold** words")
        #expect(FormatBar.activeItems(in: doc, selection: 5..<7) == ["bold"])
    }
}

@Suite("link gesture")
struct LinkGestureTests {
    let page = PageID(GlossID(high: 0x7000, low: 1))
    let doc = DocumentID(GlossID(high: 0x7000, low: 2))
    var passage: Passage { Passage(locator: Locator(scheme: LocatorScheme("x"), value: "1"), quote: "the passage") }

    @Test("either order works; one side alone explains what's missing")
    func availability() {
        let text = MarkdownParser.standard.parse("some words here")
        let notes = NotesSelection(pageID: page, range: 5..<10)
        let book = BookSelection(documentID: doc, passage: passage)
        #expect(LinkGesture.availability(notes: notes, book: book, document: text) == .ready)
        #expect(LinkGesture.availability(notes: notes, book: nil, document: text) == .needsBookSelection)
        #expect(LinkGesture.availability(notes: nil, book: book, document: text) == .needsNotesSelection)
        #expect(LinkGesture.availability(notes: NotesSelection(pageID: page, range: 3..<3), book: nil, document: text) == .needsBoth)
        #expect(LinkGesture.availability(notes: NotesSelection(pageID: page, range: 0..<0), book: book, document: text).hint == "now select some words in your notes")
    }

    @Test("selections that can't be links are reported")
    func notLinkable() {
        let text = MarkdownParser.standard.parse("line one\nline two")
        let notes = NotesSelection(pageID: page, range: 2..<12)
        #expect(LinkGesture.availability(notes: notes, book: BookSelection(documentID: doc, passage: passage), document: text) == .notLinkable)
    }

    @Test("performing wraps the words in a passage link")
    func perform() {
        let target = LinkTargetID(GlossID(high: 0x7000, low: 9))
        let source = "some words here"
        let result = LinkGesture.edit(in: MarkdownParser.standard.parse(source), selection: 5..<10, target: target)!
        #expect(result.apply(to: source) == "some [words](gloss://passage/\(target)) here")
    }

    @Test("add to notes inserts a quote line at the caret or the end")
    func quote() {
        let target = LinkTargetID(GlossID(high: 0x7000, low: 9))
        let atCaret = LinkGesture.quoteInsertion(of: passage, target: target, into: "a\nb", caret: 1)
        #expect(atCaret.body == "a\n> the passage [↗](gloss://passage/\(target))\nb")
        let atEnd = LinkGesture.quoteInsertion(of: passage, target: target, into: "a", caret: nil)
        #expect(atEnd.body.hasSuffix("[↗](gloss://passage/\(target))\n"))
    }

    @Test("the row covering a paragraph matches by overlap, terminator or not")
    func rowCovering() {
        let row = SubpageRow(lineRange: 4..<19, pageID: PageID(GlossID(high: 1, low: 1)), title: "t", isTrashed: false)
        // The paragraph's element range without its newline, with it, and the bare line.
        for range in [4..<19, 4..<20, 5..<18] {
            #expect(SubpageRows.row(covering: range, in: [row])?.lineRange == 4..<19, "\(range)")
        }
        // Neighbouring paragraphs don't match, and degenerate ranges match nothing.
        for range in [0..<4, 19..<25, 7..<7] {
            #expect(SubpageRows.row(covering: range, in: [row]) == nil, "\(range)")
        }
        #expect(SubpageRows.row(covering: 4..<20, in: []) == nil)
    }

    @Test("a caret inside a row's hidden markdown crosses the row from an end, or goes to the nearer end")
    func caretInRow() {
        let id = PageID(GlossID(high: 1, low: 1))
        let rows = [SubpageRow(lineRange: 4..<19, pageID: id, title: "t", isTrashed: false),
                    SubpageRow(lineRange: 20..<35, pageID: id, title: "u", isTrashed: false)]
        // → from the row's start and ← from its end step over it, rather than back where they came from.
        #expect(SubpageRows.caret(5, from: 4, in: rows) == 19)
        #expect(SubpageRows.caret(18, from: 19, in: rows) == 4)
        #expect(SubpageRows.caret(21, from: 20, in: rows) == 35)
        // From elsewhere (↑ or ↓, a click), the nearer end.
        for (location, previous, expected) in [(6, 0, 4), (17, 0, 19), (25, 10, 20), (30, nil, 35)] as [(Int, Int?, Int)] {
            #expect(SubpageRows.caret(location, from: previous, in: rows) == expected, "\(location) from \(String(describing: previous))")
        }
        // The line's ends and the text outside rows are left alone.
        for location in [0, 4, 19, 20, 35, 40] {
            #expect(SubpageRows.caret(location, from: 5, in: rows) == nil, "\(location)")
        }
    }
}
