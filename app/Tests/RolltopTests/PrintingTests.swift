import AppKit
import Observation
import PDFKit
@testable import Rolltop
import RolltopCore
@testable import RolltopEditor
@testable import RolltopNotes
@testable import RolltopTestSupport
import Synchronization
import Testing

/// Print…, up to a PDF in a temporary folder. No test shows a print panel or uses a printer.
@MainActor
@Suite(.serialized) struct PrintingTests {
    private let mac: TestMac
    private let appearance: AppearanceSettings
    private let settings: PrintSettings
    private let printer: Printer
    private let directory: TemporaryDirectory
    private var notes: NotesModel { get throws { try #require(mac.app.notes) } }

    init() throws {
        mac = try TestMac()
        directory = try TemporaryDirectory()
        appearance = AppearanceSettings(defaults: mac.defaults, setAppearance: { _ in })
        settings = PrintSettings(defaults: mac.defaults)
        printer = Printer(
            app: mac.app, composers: mac.composers, account: mac.flow.account, appearance: appearance, settings: settings
        )
        printer.run = { _, _ in Issue.record("Something was printed") }
    }

    /// Sets `operation` to write a PDF, without any panel.
    private func setUp(_ operation: NSPrintOperation, file: URL, change: (NSPrintInfo) -> Void = { _ in }) {
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        let info = operation.printInfo
        info.paperSize = NSSize(width: 595, height: 842)
        (info.topMargin, info.leftMargin, info.bottomMargin, info.rightMargin) = (90, 72, 90, 72)
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        change(info)
    }

    /// What Print… would print now, with the job's name.
    private func printed(change: @escaping (NSPrintInfo) -> Void = { _ in }) async throws -> (pdf: PDFDocument, name: String?) {
        let file = directory.url.appending(path: "\(UUID().uuidString).pdf")
        var name: String?
        printer.run = { operation, whenDone in
            setUp(operation, file: file, change: change)
            name = operation.jobTitle
            #expect(operation.run())
            whenDone()
        }
        await printer.print()
        #expect(!printer.isPrinting && !printer.isSlow)
        return (try #require(PDFDocument(url: file)), name)
    }

    private func open(_ text: String) throws -> UUID {
        try notes.createNote(in: nil)
        let id = try #require(try notes.openNoteID)
        try notes.edit(id, text: text)
        return id
    }

    // MARK: Notes

    @Test func anOpenNoteWithUnsavedWords() async throws {
        #expect(!printer.canPrint)
        let id = try open("# Zebra: a/b\n\nSaved **words**")
        #expect(try notes.save())
        try notes.edit(id, text: "# Zebra: a/b\n\nSaved **words** and new ones")
        let before = try mac.app.vault?.note(id: id)
        #expect(printer.canPrint)
        let (pdf, name) = try await printed()
        #expect(pdf.pageCount == 1)
        #expect(pdf.string?.contains("Saved words and new ones") == true)
        #expect(pdf.string?.contains("*") == false && pdf.string?.contains("#") == false)
        #expect(name == "Zebra- a-b")
        // The note is as it was, and what wasn't saved still isn't.
        #expect(try notes.text == "# Zebra: a/b\n\nSaved **words** and new ones")
        #expect(try mac.app.vault?.note(id: id) == before)
        try notes.closeNote()
        #expect(!printer.canPrint)
    }

    @Test func thePanelsPaperCounts() async throws {
        _ = try open("# Zebra\n\n" + (1...100).map { "Row \($0)." }.joined(separator: "\n"))
        let portrait = try await printed().pdf
        #expect(portrait.pageCount == 3)
        let page = try #require(portrait.page(at: 0))
        // A4.
        #expect(abs(page.bounds(for: .mediaBox).width - 595) < 1 && abs(page.bounds(for: .mediaBox).height - 842) < 1)
        func left(_ word: String, _ page: PDFPage) throws -> CGRect {
            try #require(page.selection(for: (page.string! as NSString).range(of: word))).bounds(for: page)
        }
        let title = try left("Zebra", page)
        #expect(abs(title.minX - 72) < 1.5 && title.maxY < 752 && title.maxY > 720)

        let landscape = try await printed { $0.orientation = .landscape }.pdf
        #expect(landscape.pageCount > 3)
        let wide = try #require(landscape.page(at: 0))
        #expect(try #require(wide.string).contains("Zebra"))

        let margins = try await printed { $0.leftMargin = 200 }.pdf
        #expect(abs(try left("Zebra", try #require(margins.page(at: 0))).minX - 200) < 1.5)

        // Half as big, in the same margins.
        let small = try await printed { $0.scalingFactor = 0.5 }.pdf
        #expect(small.pageCount == 2)
        let half = try left("Zebra", try #require(small.page(at: 0)))
        #expect(abs(half.minX - 72) < 1.5 && abs(half.height * 2 - title.height) < 1)

        let second = try await printed {
            $0.dictionary()[NSPrintInfo.AttributeKey.allPages] = false
            $0.dictionary()[NSPrintInfo.AttributeKey.firstPage] = 2
            $0.dictionary()[NSPrintInfo.AttributeKey.lastPage] = 2
        }.pdf
        #expect(second.pageCount == 1)
        #expect(second.string?.contains("Zebra") == false && second.string?.contains("Row 60.") == true)
    }

    /// As after the panel. The main thread is free while macOS prints.
    @Test func theWindowGoesOnWhilePrinting() async throws {
        let words = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 20) + "\n\n"
        let layout = PrintLayout(PrintedText(title: "T", markdown: "# T\n\n" + String(repeating: words, count: 300), style: .standard))
        let job = PrintJob(layout: layout, options: PrintOptions())
        let operation = PrintView.operation(printing: job, name: "T", info: NSPrintInfo())
        let file = directory.url.appending(path: "long.pdf")
        setUp(operation, file: file)
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let delegate = Delegate()
        operation.runModal(for: window, delegate: delegate, didRun: #selector(Delegate.didRun), contextInfo: nil)
        try await mac.wait { delegate.result.withLock { $0 != nil } }
        let result = try #require(delegate.result.withLock { $0 })
        #expect(result.success && !result.wasOnMainThread)
        #expect(try #require(PDFDocument(url: file)).pageCount == job.pages?.count)
    }

    private final class Delegate: NSObject, Sendable {
        let result = Mutex<(success: Bool, wasOnMainThread: Bool)?>(nil)

        @objc func didRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
            result.withLock { $0 = (success, Thread.isMainThread) }
        }
    }

    // MARK: Letters

    private func signIn() async throws {
        mac.store.session = session("token")
        _ = mac.letters
        try await mac.flow.account.restore()
        try await mac.wait { mac.letters.isIdle }
    }

    @Test func aLetterThatIsBeingWritten() async throws {
        try await signIn()
        _ = try open("# Zebra\n\nThe note")
        mac.composer.start(.note(try #require(try notes.openNoteID)))
        mac.composer.edit("# Zebra\n\nThe letter", generation: mac.composer.generation)
        #expect(try await printed().pdf.string?.hasPrefix("From: Ada\nNot sent yet\nZebra\nThe letter") == true)
        mac.composer.name = "Ben"
        #expect(try await printed().pdf.string?.hasPrefix("From: Ada\nTo: Ben\nNot sent yet\nZebra\nThe letter") == true)
        #expect(mac.composer.text == "# Zebra\n\nThe letter")
    }

    // MARK: The lock

    @Test func lockedNotesAreNotPrinted() async throws {
        try await mac.flow.account.signIn(name: "Ada", address: "address", password: "password")
        try await mac.flow.account.turnOnLock(password: "password")
        _ = try open("# Zebra\n\n" + String(repeating: "Words. ", count: 100_000))
        // Locked while the pages are being made. Printing goes on only on the main thread, where
        // the lock has its place in the line first.
        withObservationTracking { _ = printer.isPrinting } onChange: { [mac, printer] in
            Task { @MainActor in
                #expect(printer.isPrinting)
                try mac.flow.account.lockNow()
            }
        }
        await printer.print()
        #expect(mac.app.lockedName == "Ada" && !printer.isPrinting && !printer.canPrint)
        await printer.print()
    }

    // MARK: The panel's options

    @Test func thePreviewFollowsTheOptions() async throws {
        _ = try open("# Zebra\n\nWords")
        var controller: PrintOptionsController?
        var pages: [String] = []
        let folder = directory.url
        printer.run = { operation, whenDone in
            controller = operation.printPanel.accessoryControllers.first as? PrintOptionsController
            #expect(operation.printPanel.options.isSuperset(of: [.showsPreview, .showsPaperSize, .showsOrientation, .showsPageRange]))
            setUp(operation, file: folder.appending(path: "a.pdf"))
            let changes = controller?.changes ?? 0
            settings.options.title = .off
            #expect(controller?.changes == changes + 1)
            #expect(operation.run())
            pages.append(PDFDocument(url: folder.appending(path: "a.pdf"))?.string ?? "")
            whenDone()
        }
        await printer.print()
        #expect(pages.count == 1 && !pages[0].contains("Zebra") && pages[0].contains("Words"))
        let panel = try #require(controller)
        #expect(panel.keyPathsForValuesAffectingPreview() == ["changes"])
        #expect(panel.view.fittingSize.width > 200 && panel.view.fittingSize.height > 80)
        #expect(panel.localizedSummaryItems().map { $0[.itemDescription] } == ["Off", "Footer, center"])
        // The next panel begins with the same.
        #expect(PrintSettings(defaults: mac.defaults).options == PrintOptions(title: .off))
    }

    @Test func optionsAreRemembered() {
        #expect(settings.options == PrintOptions(title: .firstPage, hasPageNumbers: true, numberAlignment: .center, numberEdge: .footer))
        let chosen = PrintOptions(title: .header, hasPageNumbers: false, numberAlignment: .right, numberEdge: .header)
        settings.options = chosen
        #expect(PrintSettings(defaults: mac.defaults).options == chosen)
        mac.defaults.set("other", forKey: "printTitle")
        #expect(PrintSettings(defaults: mac.defaults).options.title == .firstPage)
    }
}
