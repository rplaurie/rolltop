import Foundation
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

@Suite struct ExportNamesTests {
    @Test(arguments: [
        ("Shopping", "Shopping"),
        ("../../etc/passwd", "-..-etc-passwd"),
        ("/Users/ada", "-Users-ada"),
        ("C:\\Windows", "C--Windows"),
        ("12:30 | \"Tea\" <now>?*", "12-30 - Tea now"),
        (".hidden", "hidden"),
        ("..", "Untitled"),
        ("", "Untitled"),
        ("???", "Untitled"),
        ("\u{200B}\u{2060}", "Untitled"),
        ("The end. . ", "The end"),
        ("a\u{0}b\nc\td\u{2028}e", "a b c d e"),
        // Would look like "invoice exe.md" the other way round.
        ("invoice\u{202E}dm.exe", "invoicedm.exe"),
        ("con", "_con"),
        ("NUL.txt", "_NUL.txt"),
        ("Com1", "_Com1"),
        ("LPT³ .a", "_LPT³ .a"),
        ("Console", "Console"),
        ("COM10", "COM10"),
        ("👩‍👩‍👧 Été — 日本語", "👩‍👩‍👧 Été — 日本語"),
        // The same with separate accents.
        ("E\u{301}te\u{301}", "Été"),
    ])
    func titles(title: String, name: String) {
        #expect(Array(ExportNames.safeName(title).unicodeScalars) == Array(name.unicodeScalars))
    }

    @Test func longTitles() {
        #expect(ExportNames.safeName(String(repeating: "a", count: 500)) == String(repeating: "a", count: 80))
        // The cut leaves neither a space at the end nor half an emoji.
        #expect(ExportNames.safeName(String(repeating: "a", count: 79) + " b") == String(repeating: "a", count: 79))
        let families = ExportNames.safeName(String(repeating: "👩‍👩‍👧", count: 100))
        #expect(!families.isEmpty && families.allSatisfy { $0 == "👩‍👩‍👧" })
        let accents = ExportNames.safeName("a" + String(repeating: "\u{301}", count: 5000))
        for name in [families, accents, ExportNames.safeName(String(repeating: "ế", count: 100))] {
            #expect(name.decomposedStringWithCanonicalMapping.utf8.count <= 160)
        }
        #expect(ExportNames.safeName(String(repeating: ".", count: 100) + "a") == "a")
    }

    @Test func takenNamesGetANumber() {
        var names = ExportNames()
        func name(_ title: String, _ folder: String = "a") -> String { names.name(for: title, ending: ".md", in: folder) }
        #expect(["Note", "note", "NOTE", "Note 2", "Note"].map { name($0) } == ["Note.md", "note 2.md", "NOTE 3.md", "Note 2 2.md", "Note 4.md"])
        #expect(name("Note", "b") == "Note.md")
        #expect(["Straße", "STRASSE"].map { name($0) } == ["Straße.md", "STRASSE 2.md"])
        #expect(["Σίσυφος", "ΣΊΣΥΦΟΣ"].map { name($0) } == ["Σίσυφος.md", "ΣΊΣΥΦΟΣ 2.md"])
        #expect(["a\u{200D}b", "ab"].map { name($0) } == ["a\u{200D}b.md", "ab 2.md"])
        // A folder can take the name of a file.
        #expect(names.name(for: "x.md", in: "c") == "x.md")
        #expect(name("X", "c") == "X 2.md")
    }

    @Test func manyNotesWithTheSameNameAreFast() {
        var names = ExportNames()
        let start = ContinuousClock.now
        for _ in 0..<20_000 { _ = names.name(for: "", in: "a") }
        #expect(names.name(for: "", in: "a") == "Untitled 20001")
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    /// The disk that the tests run on never takes two of these names for the same file.
    @Test func theDiskKeepsNamesApart() throws {
        let directory = try TemporaryDirectory()
        var names = ExportNames()
        let titles = [
            "ß", "ss", "SS", "ẞ", "é", "e\u{301}", "É", "ſ", "s", "K", "k", "Å", "å", "ﬁ", "fi", "İ", "i", "ı", "I",
            "ς", "σ", "Σ", "ǆ", "ǅ", "ΐ", "ΐ", "가", "\u{1100}\u{1161}", "a\u{200D}", "a", "❤️", "❤", "ᾳ", "αι", "Ω", "ω",
        ]
        for title in titles {
            let file = directory.url.appending(path: names.name(for: title, in: ""))
            try Data().write(to: file, options: .withoutOverwriting)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).count == titles.count)
    }
}
