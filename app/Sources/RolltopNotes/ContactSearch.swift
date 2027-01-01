import Foundation
import Observation
import RolltopCore

/// Finds contacts by what they have in them. Case and accents don't matter.
enum ContactSearch {
    /// The contacts that have each word of `query` somewhere, in their order. None for an empty query.
    static func matches(_ query: String, in contacts: [Contact], withAddresses: Bool, limit: Int = .max) -> [Contact] {
        let words = query.split(whereSeparator: \.isWhitespace).map(Word.init)
        if words.isEmpty { return [] }
        var found: [Contact] = []
        for contact in contacts {
            let isMatch = words.allSatisfy { word in
                word.isIn(contact.name) || withAddresses && contact.address.map(word.isIn) == true
            }
            if isMatch { found.append(contact) }
            if found.count == limit { break }
        }
        return found
    }

    private struct Word {
        let text: Substring
        /// Lowercase, if it's all ASCII.
        let ascii: [UInt8]?

        init(_ text: Substring) {
            self.text = text
            ascii = text.utf8.allSatisfy { $0 < 128 } ? text.utf8.map(Self.lowercase) : nil
        }

        private static func lowercase(_ byte: UInt8) -> UInt8 { 65...90 ~= byte ? byte + 32 : byte }

        /// Foundation takes some microseconds for each name, which is too long for thousands of them
        /// on each key press. It's only needed for letters that aren't ASCII.
        func isIn(_ whole: String) -> Bool {
            guard let ascii, whole.utf8.allSatisfy({ $0 < 128 }) else {
                return whole.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            var rest = whole.utf8[...]
            while rest.count >= ascii.count {
                if zip(rest, ascii).allSatisfy({ Self.lowercase($0) == $1 }) { return true }
                rest.removeFirst()
            }
            return false
        }
    }
}

/// The contacts that fit the name that the user is typing. None is chosen until the user says so:
/// a letter can't be taken back, and someone new may have a name like a contact's.
@MainActor
@Observable
public final class ContactSuggestions {
    /// More would cover the letter.
    static let limit = 5

    public private(set) var contacts: [Contact] = []
    /// The place in `contacts` that Return chooses.
    public private(set) var highlighted: Int?

    public var isOpen: Bool { !contacts.isEmpty }
    public var highlightedContact: Contact? { highlighted.map { contacts[$0] } }

    func search(_ name: String, in all: [Contact]) {
        show(ContactSearch.matches(name, in: all, withAddresses: false, limit: Self.limit))
    }

    public func close() { show([]) }

    private func show(_ new: [Contact]) {
        if highlighted != nil { highlighted = nil }
        if contacts != new { contacts = new }
    }

    /// Goes down from the name into the list, and back up. Returns false if there is no list.
    public func move(by offset: Int) -> Bool {
        guard isOpen else { return false }
        let place = (highlighted ?? -1) + offset
        let new = place < 0 ? nil : min(place, contacts.count - 1)
        if highlighted != new { highlighted = new }
        return true
    }
}

/// The user's contacts as in an address book, with a search.
@MainActor
@Observable
public final class ContactList {
    public var query = "" {
        didSet { if query != oldValue { search() } }
    }
    public private(set) var contacts: [Contact]
    /// Goes up with each change of `contacts`, so that views don't compare them all.
    public private(set) var change = 0
    /// What Return chooses.
    public private(set) var highlighted: UUID?

    @ObservationIgnored private let all: [Contact]

    public init(_ contacts: [Contact], highlighted: UUID? = nil) {
        (all, self.contacts, self.highlighted) = (contacts, contacts, highlighted)
    }

    private func search() {
        let isEverything = query.allSatisfy(\.isWhitespace)
        contacts = isEverything ? all : ContactSearch.matches(query, in: all, withAddresses: true)
        change += 1
        highlighted = isEverything ? nil : contacts.first?.id
    }

    public func move(by offset: Int) {
        guard !contacts.isEmpty else { return }
        let place = contacts.firstIndex { $0.id == highlighted }.map { $0 + offset } ?? (offset > 0 ? 0 : contacts.count - 1)
        let new = contacts[min(max(place, 0), contacts.count - 1)].id
        if highlighted != new { highlighted = new }
    }

    /// What `contact` is under in an address book. Nil without a name.
    public nonisolated static func letter(of contact: Contact) -> String? {
        contact.name.first { !$0.isWhitespace }.map { $0.isLetter ? $0.uppercased() : "#" }
    }
}
