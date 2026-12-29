import Foundation
import RolltopCore
import Synchronization
import System

/// How much an export has written.
public struct ExportSummary: Equatable, Sendable {
    public var notes = 0
    public var letters = 0
    /// What the vault has but can't read, because it is damaged.
    public var unreadable = 0
}

/// Why an export stopped. There is no new file then, and one that was there is as before.
enum ExportFailure: Error, Equatable {
    /// The notes were locked, or are moving to another key.
    case closed
    case vault(VaultError)
    case disk(Errno)
    /// More than 4 GB.
    case tooLarge
    case other(String)
}

/// Writes all notes and letters of a vault into one .zip file of Markdown files:
///
///     Rolltop Export 2026-12-28/
///         Notes/      the notes in their folders, each exactly as it is stored
///         Inbox/      letters, with whom they are from and when above the text
///         Sent/       the same, and letters that are on their way
///         Drafts/     letters that haven't been sent
///
/// This takes a while, so run it off the main thread. It reads one note at a time, and between
/// two of them the vault is free for the user and for syncing. Cancelling the task stops it.
struct Exporter {
    struct Progress: Equatable, Sendable {
        var done = 0
        var total: Int
    }

    /// Folders deeper than this go to the top of Notes. Otherwise macOS couldn't unpack them:
    /// it allows 1024 bytes for a whole path.
    private static let maxFolderPath = 600

    private let vault: any VaultProtocol
    private let unsent: () throws -> [UnsentLetter]
    private let now: Date
    private let timeZone: TimeZone
    private let locale: Locale
    private let report: (Progress) -> Void

    private let root: String
    private var zip: ZipWriter
    private var names = ExportNames()
    private var summary = ExportSummary()
    private var progress = Progress(total: 0)
    /// Where the folders are in the .zip file.
    private var folders: [UUID: String] = [:]
    private var seen: Set<UUID> = []
    private var unreadable: Set<UUID> = []

    /// Writes the .zip file to `destination` once it is complete, also over another file.
    static func export(
        _ vault: any VaultProtocol, unsent: @escaping () throws -> [UnsentLetter], to destination: URL,
        by partial: PartialFile = PartialFile(), now: Date = .now, timeZone: TimeZone = .current,
        locale: Locale = .current, report: @escaping (Progress) -> Void = { _ in }
    ) throws -> ExportSummary {
        defer { partial.discard() }
        do {
            let file = try partial.create(for: destination)
            let summary = try file.closeAfter {
                var exporter = Exporter(
                    vault: vault, unsent: unsent, now: now, timeZone: timeZone, locale: locale, report: report,
                    root: folderName(on: now, timeZone: timeZone), zip: ZipWriter(to: file, timeZone: timeZone)
                )
                try exporter.run()
                // So that a full or unplugged disk is noticed before the file takes its place.
                if fsync(file.rawValue) != 0 { throw Errno(rawValue: errno) }
                return exporter.summary
            }
            try Task.checkCancellation()
            try partial.move(to: destination)
            return summary
        } catch let error as CancellationError {
            throw error
        } catch {
            // Its folder was deleted under it.
            if partial.isDiscarded { throw CancellationError() }
            throw Self.failure(error)
        }
    }

    /// The name of the folder in the .zip file, and of the file without its ending.
    static func folderName(on date: Date, timeZone: TimeZone = .current) -> String {
        "Rolltop Export \(date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()))"
    }

    private static func failure(_ error: any Error) -> ExportFailure {
        switch error {
        case let failure as ExportFailure: return failure
        case VaultError.Closed: return .closed
        case let error as VaultError: return .vault(error)
        case let error as Errno: return .disk(error)
        case is ZipWriter.TooLarge: return .tooLarge
        default:
            let error = error as NSError
            for case let cause as NSError in [error] + error.underlyingErrors where cause.domain == NSPOSIXErrorDomain {
                return .disk(Errno(rawValue: CInt(cause.code)))
            }
            return .other(error.localizedDescription)
        }
    }

    private init(
        vault: any VaultProtocol, unsent: @escaping () throws -> [UnsentLetter], now: Date, timeZone: TimeZone,
        locale: Locale, report: @escaping (Progress) -> Void, root: String, zip: ZipWriter
    ) {
        self.vault = vault
        self.unsent = unsent
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
        self.report = report
        self.root = root
        self.zip = zip
    }

    private mutating func run() throws {
        let entries = try vault.entries()
        // Before Sent, so that one which is sent meanwhile is there twice instead of not at all.
        let unsent = try unsent()
        let inbox = try vault.letters(mailbox: .inbox)
        let sent = try vault.letters(mailbox: .sent)
        let drafts = try vault.drafts()
        progress.total = entries.count { $0.kind == .note } + inbox.count + sent.count + unsent.count + drafts.count
        report(progress)

        try zip.addFolder(root, modified: now)
        try zip.addFolder("\(root)/Notes", modified: now)
        try add(entries)
        // A sync can put the text that a note had until now into a new note.
        try addNewEntries()
        try add(inbox, to: "\(root)/Inbox")
        try add(sent, to: "\(root)/Sent")
        for letter in unsent { try add(letter, to: "\(root)/Sent") }
        try add(drafts, to: "\(root)/Drafts")
        // One may have been moved to the desk meanwhile.
        try addNewEntries()
        try Task.checkCancellation()
        try zip.finish()
        summary.unreadable = unreadable.union(vault.unreadableRecords()).count
    }

    // MARK: Notes

    private mutating func addNewEntries() throws {
        while case let new = try vault.entries().filter({ !seen.contains($0.id) }), !new.isEmpty {
            progress.total += new.count { $0.kind == .note }
            try add(new)
        }
    }

    private mutating func add(_ entries: [Entry]) throws {
        let known = Set(entries.map(\.id)).union(folders.keys)
        var children: [UUID?: [Entry]] = [:]
        for entry in Self.sorted(entries) {
            seen.insert(entry.id)
            // The top level, if the folder went away between two looks at the vault.
            let parent = entry.parentId.flatMap { known.contains($0) ? $0 : nil }
            children[parent, default: []].append(entry)
        }
        var waiting: [UUID?] = [nil] + folders.keys.sorted { $0.uuidString < $1.uuidString }.filter { children[$0] != nil }
        while let parent = waiting.popLast() {
            let path = parent.flatMap { folders[$0] } ?? "\(root)/Notes"
            for entry in children[parent] ?? [] {
                try Task.checkCancellation()
                switch entry.kind {
                case .folder:
                    let base = path.utf8.count > Self.maxFolderPath ? "\(root)/Notes" : path
                    let folder = "\(base)/\(names.name(for: displayTitle(entry.title), in: base))"
                    try zip.addFolder(folder, modified: now)
                    folders[entry.id] = folder
                    waiting.append(entry.id)
                case .note: try addNote(entry, to: path)
                }
            }
        }
    }

    private mutating func addNote(_ entry: Entry, to folder: String) throws {
        try step(entry.id) { exporter in
            let note = try exporter.vault.note(id: entry.id)
            let name = exporter.names.name(for: displayTitle(note.title), ending: ".md", in: folder)
            let modified = note.editedAt ?? note.createdAt ?? exporter.now
            try exporter.zip.addFile(
                "\(folder)/\(name)", contents: Data(note.body.utf8), modified: modified, created: note.createdAt
            )
            exporter.summary.notes += 1
        }
    }

    /// Writes one note or letter, unless it is damaged or was deleted meanwhile.
    private mutating func step(_ id: UUID, _ write: (inout Exporter) throws -> Void) throws {
        try Task.checkCancellation()
        do {
            try autoreleasepool { try write(&self) }
        } catch VaultError.NotFound {
        } catch VaultError.Tampered {
            unreadable.insert(id)
        }
        progress.done += 1
        if progress.done % max(progress.total / 100, 1) == 0 { report(progress) }
    }

    /// Folders first, then by name. The same each time, so that the numbers behind names that
    /// are taken stay the same too: of two notes, the older one has the lower number.
    private static func sorted(_ entries: [Entry]) -> [Entry] {
        entries.map { (entry: $0, key: ExportNames.key(ExportNames.safeName(displayTitle($0.title)))) }.sorted { a, b in
            if a.entry.kind != b.entry.kind { return a.entry.kind == .folder }
            if a.key != b.key { return a.key < b.key }
            let (first, second) = (a.entry.createdAt ?? .distantPast, b.entry.createdAt ?? .distantPast)
            return first == second ? a.entry.id.uuidString < b.entry.id.uuidString : first < second
        }.map(\.entry)
    }

    // MARK: Letters

    /// `letters` are the newest first.
    private mutating func add(_ letters: [LetterEntry], to folder: String) throws {
        let letters = letters.sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date < $1.date }
        for entry in letters {
            try step(entry.id) { exporter in
                let letter = try exporter.vault.letter(id: entry.id)
                let entry = letter.entry
                let facts = LetterFacts.facts(of: entry, date: exporter.text(for:))
                try exporter.addLetter(entry.title, facts, letter.body, date: entry.date, to: folder)
            }
        }
    }

    private mutating func add(_ letter: UnsentLetter, to folder: String) throws {
        // It has been read already, and has no id to look for.
        try step(UUID()) { exporter in
            let facts = LetterFacts.facts(
                unsentTo: letter.recipientName, writtenAt: letter.writtenAt, mayBeSent: letter.mayBeSent, date: exporter.text(for:)
            )
            try exporter.addLetter(letter.title, facts, letter.body, date: letter.writtenAt, to: folder, mark: " (not sent)")
        }
    }

    private mutating func add(_ drafts: [DraftEntry], to folder: String) throws {
        let drafts = drafts.sorted { a, b in
            let (first, second) = (a.createdAt ?? .distantPast, b.createdAt ?? .distantPast)
            return first == second ? a.id.uuidString < b.id.uuidString : first < second
        }
        for entry in drafts {
            try step(entry.id) { exporter in
                let draft = try exporter.vault.draft(id: entry.id)
                let facts = LetterFacts.facts(
                    unsentTo: draft.entry.answers?.name, writtenAt: draft.entry.editedAt, mayBeSent: false, date: exporter.text(for:)
                )
                try exporter.addLetter(
                    draft.entry.title, facts, draft.body, date: draft.entry.editedAt ?? exporter.now, to: folder
                )
            }
        }
    }

    private mutating func addLetter(
        _ title: String, _ facts: [String], _ body: String, date: Date, to folder: String, mark: String = ""
    ) throws {
        let title = title.isEmpty ? "Letter without a title" : title
        let name = names.name(for: title, ending: "\(mark).md", in: folder)
        let text = facts.map { "- \($0)\n" }.joined() + "\n---\n\n" + body
        try zip.addFile("\(folder)/\(name)", contents: Data(text.utf8), modified: date, created: date)
        summary.letters += 1
    }

    private func text(for date: Date) -> String {
        date.formatted(
            Date.FormatStyle(date: .long, time: .shortened, locale: locale, timeZone: timeZone).timeZone()
        )
    }
}

/// The .zip file until it is complete. It is in a private folder on the same disk as its
/// destination, so that it can take its place in one step.
final class PartialFile: Sendable {
    private enum State {
        case new
        case writing(folder: URL)
        case discarded
    }

    private let state = Mutex(State.new)

    var isDiscarded: Bool {
        state.withLock { if case .discarded = $0 { true } else { false } }
    }

    /// Where the file is until it's complete.
    var folder: URL? {
        state.withLock { if case .writing(let folder) = $0 { folder } else { nil } }
    }

    fileprivate func create(for destination: URL) throws -> FileDescriptor {
        try state.withLock { state in
            guard case .new = state else { throw CancellationError() }
            let folder = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true
            )
            state = .writing(folder: folder)
            return try FileDescriptor.open(
                Self.file(in: folder).path(percentEncoded: false), .writeOnly, options: [.create, .exclusiveCreate],
                permissions: .ownerReadWrite
            )
        }
    }

    fileprivate func move(to destination: URL) throws {
        try state.withLock { state in
            guard case .writing(let folder) = state else { throw CancellationError() }
            let (from, to) = (Self.file(in: folder).path(percentEncoded: false), destination.path(percentEncoded: false))
            if rename(from, to) != 0 { throw Errno(rawValue: errno) }
        }
    }

    /// Deletes the file, unless it is complete and in its place. Works from any thread, also
    /// while it's being written: that then fails.
    func discard() {
        state.withLock { state in
            if case .writing(let folder) = state { try? FileManager.default.removeItem(at: folder) }
            state = .discarded
        }
    }

    private static func file(in folder: URL) -> URL { folder.appending(path: "export.zip") }
}
