import AppKit
@testable import RolltopEditor
import Testing

@Suite struct EditorFontTests {
    @Test func everyFaceComesFromItsBundledFile() throws {
        for font in EditorFont.allCases {
            var names: Set<String> = []
            for face in EditorFont.Face.allCases {
                let loaded = font.font(face, size: 17)
                let file = try #require(CTFontCopyAttribute(loaded, kCTFontURLAttribute) as? URL)
                #expect(file.standardizedFileURL.path == font.url(face).standardizedFileURL.path)
                #expect(loaded.familyName == font.name)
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
        for font in EditorFont.allCases {
            for face in EditorFont.Face.allCases {
                #expect(NSFont(name: font.font(face, size: 12).fontName, size: 12) != nil)
            }
        }
    }

    @Test func everyFamilyShipsItsLicence() throws {
        for font in EditorFont.allCases {
            let folder = font.url(.regular).deletingLastPathComponent()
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
