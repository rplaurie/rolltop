import Foundation
import RolltopCore
@testable import RolltopNotes
@testable import RolltopTestSupport
import Testing

/// Titles that an older version of the app stored with the marks of the text.
@MainActor
@Suite struct OldTitlesTests {
    private let directory: TemporaryDirectory
    private let url: URL
    private let keys = MemoryKeyStore(key: Data(repeating: 1, count: 32))
    private let settings = SettingsDomain()
    private static let notes = [
        ("`code` and ~~old~~", "# `code` and ~~old~~\n\nText", "code and old"),
        ("2 \\* 3 \\# 4", "# 2 \\* 3 \\# 4", "2 * 3 # 4"),
        ("5 * 6 # 7", "# 5 * 6 # 7\nText", "5 * 6 # 7"),
        ("**Underlined**", "**Underlined**\n===\nText", "Underlined"),
        ("Plain", "# Plain", "Plain"),
    ]

    init() throws {
        directory = try TemporaryDirectory()
        url = directory.url.appending(path: "vault.sqlite")
        let vault = try Vault.open(path: url.path, key: keys.key!)
        let folder = try vault.createFolder(parentId: nil, title: "*Work* #1").id
        for (title, body, _) in Self.notes { _ = try vault.createNote(parentId: folder, title: title, body: body) }
        vault.close()
    }

    @Test func theyShowWithoutMarksEverywhere() throws {
        let vault = try VaultOpener(vaultURL: url, keyStore: keys).open()
        let expected = Set(Self.notes.map(\.2))
        let model = NotesModel(vault: vault, defaults: settings.defaults)
        #expect(Set(model.notes.map(\.title)) == expected)
        #expect(model.folders.map(\.title) == ["*Work* #1"])
        for (query, title) in [("code and old", "code and old"), ("2 * 3", "2 * 3 # 4"), ("underlined", "Underlined")] {
            model.searchText = query
            #expect(model.notes.map(\.title) == [title])
        }

        let file = directory.url.appending(path: "export.zip")
        try Exporter.export(vault, unsent: { [] }, to: file, now: .now, timeZone: .gmt, locale: Locale(identifier: "en_GB"), report: { _ in })
        let zip = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        for title in expected { #expect(zip.contains("/\(ExportNames.safeName(title)).md"), "\(title)") }
        // What a note says is exported as it is.
        for (_, body, _) in Self.notes { #expect(zip.contains(body)) }
    }

    private func sorted(_ vault: Vault) throws -> [Entry] { try vault.entries().sorted { $0.id.uuidString < $1.id.uuidString } }

    @Test func nothingIsWrittenUntilTheNoteChanges() throws {
        let before = try Vault.open(path: url.path, key: keys.key!)
        let old = try sorted(before)
        before.close()
        let vault = try VaultOpener(vaultURL: url, keyStore: keys).open()
        #expect(try sorted(vault).map(\.editedAt) == old.map(\.editedAt))
        let model = NotesModel(vault: vault, defaults: settings.defaults)
        let id = try #require(model.notes.first { $0.title == "code and old" }?.id)
        model.openNote(id)
        model.closeNote()
        vault.close()

        let after = try Vault.open(path: url.path, key: keys.key!)
        #expect(try sorted(after) == old)
    }
}
