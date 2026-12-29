import AppKit
@testable import RolltopEditor
import Testing

@Suite struct EditorFontTests {
    private static let bundled = EditorFont.allCases.filter { $0.url(.regular) != nil }

    @Test func savedNamesStay() {
        // Changing one of these loses the choice of everyone who made it.
        #expect(EditorFont.allCases.map(\.rawValue) == [
            "source-serif-4", "literata", "new-york", "charter", "inter", "ibm-plex-sans", "atkinson-hyperlegible-next",
            "ibm-plex-mono", "jetbrains-mono", "courier-prime", "open-dyslexic",
        ])
        #expect(EditorFont.allCases.filter { $0.url(.regular) == nil } == [.newYork, .charter])
    }

    @Test func theListHasEveryFontOnce() {
        #expect(EditorFont.Kind.allCases.flatMap(\.fonts) == EditorFont.allCases)
    }

    @Test func everyFaceIsReal() throws {
        for font in EditorFont.allCases {
            var names: Set<String> = []
            for face in EditorFont.Face.allCases {
                let loaded = font.font(face, size: 17)
                let file = try #require(CTFontCopyAttribute(loaded, kCTFontURLAttribute) as? URL)
                if let url = font.url(face) {
                    #expect(file.standardizedFileURL.path == url.standardizedFileURL.path)
                    #expect(loaded.familyName?.hasPrefix(font.name) == true)
                } else {
                    #expect(file.path.hasPrefix("/System/Library/Fonts/"))
                    #expect(loaded.fontName.contains(font.name.replacing(" ", with: "")))
                }
                #expect(loaded.pointSize == 17)
                let traits = loaded.fontDescriptor.symbolicTraits
                #expect(traits.contains(.bold) == face.isBold, "\(loaded.fontName)")
                #expect(traits.contains(.italic) == face.isItalic, "\(loaded.fontName)")
                names.insert(loaded.fontName)
            }
            #expect(names.count == 4)
        }
    }

    @Test func registeringMakesTheFontsAvailableByName() {
        EditorFont.registerAll()
        for font in Self.bundled {
            for face in EditorFont.Face.allCases {
                #expect(NSFont(name: font.font(face, size: 12).fontName, size: 12) != nil)
            }
        }
    }

    @Test func everyFamilyShipsItsLicence() throws {
        for font in Self.bundled {
            let folder = try #require(font.url(.regular)).deletingLastPathComponent()
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let licence = try #require(files.first { $0.lastPathComponent.hasPrefix("LICENSE") })
            #expect(try String(contentsOf: licence, encoding: .utf8).contains("SIL OPEN FONT LICENSE Version 1.1"))
            // Only the faces the app uses.
            #expect(files.count == EditorFont.Face.allCases.count + 1)
        }
    }

    @Test func stylesCombineIntoRealFaces() {
        for typeface in EditorFont.allCases {
            let style = EditorStyle(typeface: typeface, textSize: 15)
            #expect(style.bodyFont == typeface.font(.regular, size: 15))
            #expect(style.font(style.bodyFont, bold: true) == typeface.font(.bold, size: 15))
            #expect(style.font(style.font(style.bodyFont, bold: true), italic: true) == typeface.font(.boldItalic, size: 15))
            let heading = style.headingFont(level: 1)
            #expect(heading == typeface.font(.bold, size: 24))
            #expect(style.font(heading, italic: true) == typeface.font(.boldItalic, size: 24))
        }
    }

    @Test func codeIsMonospaced() {
        for typeface in EditorFont.allCases {
            let style = EditorStyle(typeface: typeface, textSize: 17)
            let expected = typeface.kind == .monospaced ? typeface.font(size: 17) : EditorFont.plexMono.font(size: 15)
            #expect(style.codeFont == expected)
            let widths = ["i", "W"].map { ($0 as NSString).size(withAttributes: [.font: style.codeFont]).width }
            #expect(abs(widths[0] - widths[1]) < 0.01, "\(typeface)")
        }
    }

    @Test func linesAreEquallySpacedInEveryFont() {
        for typeface in EditorFont.allCases {
            let style = EditorStyle(typeface: typeface, textSize: 20)
            let font = style.bodyFont
            let natural = font.ascender - font.descender + font.leading
            #expect(abs(natural * style.lineHeightMultiple - 33) < 0.01)
        }
    }

    @Test func equalStylesCompareEqual() {
        // The editor restyles the whole note when its style changes, so making
        // the same style again mustn't look like a change.
        #expect(EditorStyle(typeface: .inter, textSize: 18) == EditorStyle(typeface: .inter, textSize: 18))
        #expect(EditorStyle(typeface: .inter, textSize: 18) != EditorStyle(typeface: .plexSans, textSize: 18))
        #expect(EditorStyle(typeface: .inter, textSize: 18) != EditorStyle(typeface: .inter, textSize: 19))
    }
}
