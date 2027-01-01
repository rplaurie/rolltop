import Foundation
import RolltopCore
@testable import RolltopNotes
import Testing

@MainActor
@Suite struct ContactSearchTests {
    private let people = [
        Contact(id: UUID(), name: "", isNameConfirmed: false),
        Contact(id: UUID(), name: "Ben Jonson", isNameConfirmed: true, address: "221B Baker Street\nLondon"),
        Contact(id: UUID(), name: "Jon Benson", isNameConfirmed: false),
        Contact(id: UUID(), name: "Zoë", isNameConfirmed: true, address: "1 Ben Nevis Road"),
    ]

    @Test(arguments: [
        ("ben", [1, 2], [1, 2, 3]), ("JON ben", [1, 2], [1, 2]), ("zoe", [3], [3]), ("ZOË", [3], [3]), ("BËN", [1, 2], [1, 2, 3]), ("[", [], []), ("street london", [], [1]),
        ("ben london", [], [1]), ("nobody", [], []), ("  ", [], []), ("", [], []),
    ])
    func allWordsMustMatch(query: String, byName: [Int], withAddresses: [Int]) {
        #expect(ContactSearch.matches(query, in: people, withAddresses: false) == byName.map { people[$0] })
        #expect(ContactSearch.matches(query, in: people, withAddresses: true) == withAddresses.map { people[$0] })
    }

    @Test func nobodyIsSuggestedForGood() {
        let suggestions = ContactSuggestions()
        #expect(!suggestions.move(by: 1))
        suggestions.search("ben", in: people)
        #expect(suggestions.contacts == [people[1], people[2]] && suggestions.highlighted == nil)
        #expect(suggestions.move(by: 1) && suggestions.move(by: 1) && suggestions.move(by: 1))
        #expect(suggestions.highlightedContact == people[2])
        #expect(suggestions.move(by: -1) && suggestions.move(by: -1))
        #expect(suggestions.isOpen && suggestions.highlighted == nil)
        _ = suggestions.move(by: 1)
        // What was highlighted may be someone else now.
        suggestions.search("benson", in: people)
        #expect(suggestions.highlighted == nil)
        let many = (0..<50).map { Contact(id: UUID(), name: "Ben \($0)", isNameConfirmed: true) }
        suggestions.search("ben", in: many)
        #expect(suggestions.contacts == Array(many.prefix(ContactSuggestions.limit)))
    }

    @Test func theAddressBookShowsEveryoneUntilASearch() {
        let list = ContactList(people, highlighted: people[2].id)
        #expect(list.contacts == people && list.highlighted == people[2].id)
        list.query = "nevis"
        #expect(list.contacts == [people[3]] && list.highlighted == people[3].id && list.change == 1)
        list.query = "nobody"
        list.move(by: 1)
        #expect(list.contacts.isEmpty && list.highlighted == nil)
        list.query = " "
        #expect(list.contacts == people && list.highlighted == nil)
        list.move(by: 1)
        list.move(by: -1)
        #expect(list.highlighted == people[0].id)
        list.move(by: 10)
        #expect(list.highlighted == people[3].id)
    }

    @Test func aContactIsUnderTheFirstLetterOfTheirName() {
        let names = ["ben", " Ada", "Élodie", "2Pac", "", "  "]
        let letters = names.map { ContactList.letter(of: Contact(id: UUID(), name: $0, isNameConfirmed: true)) }
        #expect(letters == ["B", "A", "É", "#", nil, nil])
    }
}
