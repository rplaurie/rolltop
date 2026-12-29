import Foundation
import RolltopCore
@testable import RolltopNotes

/// A vault far bigger than most people's: 100 folders, 5,000 notes of 250 words, and one long
/// note of 35,000 words. What is fast enough with this is fast for everyone.
///
/// Making it takes a while, so it is made once in a folder and copied for each use.
@MainActor
struct SampleVault {
    /// Where it is kept between runs. Nil in an ordinary test run.
    nonisolated static let cache = ProcessInfo.processInfo.environment["ROLLTOP_PERFORMANCE"].map { URL(filePath: $0) }

    static let key = Data(repeating: 1, count: 32)

    let path: String
    /// By title.
    let folders: [UUID]
    /// By title, without the long note.
    let notes: [UUID]
    let longNote: UUID
    /// Holds the copy, and anything else that a test wants to have removed with it.
    let directory: URL

    init() throws {
        let original = Self.cache!.appending(path: "vault.sqlite")
        if !FileManager.default.fileExists(atPath: original.path) { try Self.make(original) }
        directory = FileManager.default.temporaryDirectory.appending(path: "rolltop-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appending(path: "vault.sqlite").path
        try FileManager.default.copyItem(atPath: original.path, toPath: path)

        let vault = try Vault.open(path: path, key: Self.key)
        defer { vault.close() }
        let entries = try vault.entries().sorted { $0.title < $1.title }
        folders = entries.filter { $0.kind == .folder }.map(\.id)
        notes = entries.filter { $0.kind == .note && $0.title != Self.longTitle }.map(\.id)
        longNote = entries.first { $0.title == Self.longTitle }!.id
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let longTitle = "Long"

    private static func make(_ url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Under another name until it is complete.
        let unfinished = directory.appending(path: "\(UUID().uuidString).sqlite")
        let vault = try Vault.open(path: unfinished.path, key: key)
        var folders: [UUID] = []
        for i in 0..<100 {
            folders.append(try vault.createFolder(parentId: i % 3 == 0 ? nil : folders[i / 2], title: "Folder \(i)").id)
        }
        for i in 0..<5000 {
            let body = text(words: 250, seed: i)
            _ = try vault.createNote(parentId: i % 4 == 0 ? nil : folders[i % 100], title: NoteTitle.title(of: body), body: body)
        }
        _ = try vault.createNote(parentId: nil, title: longTitle, body: text(words: 35000, seed: 77777))
        vault.close()
        try FileManager.default.moveItem(at: unfinished, to: url)
    }

    /// Made-up words with some Markdown. The same seed gives the same text.
    private static func text(words: Int, seed: Int) -> String {
        var state = UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15
        func random(below limit: Int) -> Int {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int(state >> 33) % limit
        }
        func word() -> String {
            // Squared, so that some words are common, as in real notes.
            let rarity = Double(random(below: 1_000_000)) / 1_000_000
            var rest = Int(rarity * rarity * 6000) + 26, letters = ""
            while rest > 0 {
                letters.append(Character(UnicodeScalar(UInt8(97 + rest % 26))))
                rest /= 26
            }
            return letters + ["a", "er", "ing", "o"][random(below: 4)]
        }
        var text = "# Note \(seed) \(word()) \(word())\n\n"
        for i in 1...words {
            text += i % 37 == 0 ? "**\(word())** " : i % 61 == 0 ? "[\(word())](https://example.com) " : word() + " "
            if i % 60 == 0 { text += i % 180 == 0 ? "\n\n- " : "\n\n" }
        }
        return text
    }
}
