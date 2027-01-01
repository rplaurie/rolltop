import AppKit
import Observation
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Prints the open note or letter of the window in front.
@MainActor
@Observable
final class Printer {
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let composers: LetterComposers
    @ObservationIgnored private let account: AccountModel
    @ObservationIgnored private let appearance: AppearanceSettings
    @ObservationIgnored private let settings: PrintSettings
    /// Shows the print panel, and prints what the user agrees to. Calls back when that is over.
    /// Tests, which never show a panel, put something else here.
    @ObservationIgnored var run: (NSPrintOperation, _ whenDone: @escaping @MainActor () -> Void) -> Void

    /// Whether the pages are being made, or the panel is open, or macOS is still printing.
    private(set) var isPrinting = false
    /// Whether the pages of a long text are still being made, so that the user should know.
    private(set) var isSlow = false
    /// The window whose text is being printed.
    @ObservationIgnored private(set) var window: NotesModel.ID?
    @ObservationIgnored private let panel: PrintPanelSheet

    init(app: AppModel, composers: LetterComposers, account: AccountModel, appearance: AppearanceSettings, settings: PrintSettings = PrintSettings()) {
        self.app = app
        self.composers = composers
        self.account = account
        self.appearance = appearance
        self.settings = settings
        let panel = PrintPanelSheet()
        self.panel = panel
        run = panel.run
    }

    var canPrint: Bool { !isPrinting && PrintableText.isAvailable(in: app.frontNotes) }

    /// Makes the pages of what is open now, off the main thread, and then shows the print panel.
    func print() async {
        guard canPrint, let notes = app.frontNotes,
              let text = PrintableText(openIn: notes, composer: composers.composer(in: notes), ownName: account.signedInName)
        else { return }
        isPrinting = true
        window = notes.id
        let printed = PrintedText(
            title: text.title, facts: text.facts, markdown: text.body, hasTitle: text.hasTitle, style: appearance.editorStyle
        )
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        let paper = PrintPaper(info), locks = app.lockCount
        let notice = Task {
            // Most notes are ready before anyone could read it.
            try await Task.sleep(for: .milliseconds(100))
            // The pages can be ready by the time that this goes on.
            if !Task.isCancelled { isSlow = true }
        }
        let layout = await Task.detached(priority: .userInitiated) {
            let layout = PrintLayout(printed)
            layout.prepare(for: paper)
            return layout
        }.value
        notice.cancel()
        if isSlow { isSlow = false }
        // Nothing may show once the notes are locked or the window is closed.
        guard app.notes != nil, app.lockCount == locks, notes.isOnScreen else {
            isPrinting = false
            return
        }
        let job = PrintJob(layout: layout, options: settings.options)
        let operation = PrintView.operation(printing: job, name: text.name, info: info)
        operation.printPanel.options.formUnion([.showsCopies, .showsPageRange, .showsPaperSize, .showsOrientation, .showsScaling, .showsPreview])
        operation.printPanel.addAccessoryController(PrintOptionsController(settings: settings, job: job))
        panel.parent = notes.window
        run(operation) { [weak self] in
            self?.settings.onChange = { _ in }
            self?.isPrinting = false
        }
    }

    /// Closes the panel, because the notes are locked. What is on its way to the printer goes on.
    func closePanel() { panel.close() }
}

/// The print panel, as a sheet of the window with the text.
@MainActor
private final class PrintPanelSheet: NSObject {
    weak var parent: NSWindow?
    private weak var sheet: NSWindow?
    private var whenDone: (@MainActor () -> Void)?

    func run(_ operation: NSPrintOperation, whenDone: @escaping @MainActor () -> Void) {
        guard let window = parent ?? NSApp.mainWindow else {
            operation.run()
            return whenDone()
        }
        self.whenDone = whenDone
        let before = window.attachedSheet
        operation.runModal(for: window, delegate: self, didRun: #selector(didRun), contextInfo: nil)
        // It may open only after this.
        DispatchQueue.main.async { [weak self, weak window] in
            if let sheet = window?.attachedSheet, sheet !== before { self?.sheet = sheet }
        }
    }

    func close() {
        guard let sheet, let window = sheet.sheetParent else { return }
        // The panel can have one of its own, such as for saving a PDF.
        var sheets = [(window, sheet)]
        while let (_, last) = sheets.last, let next = last.attachedSheet { sheets.append((last, next)) }
        for (parent, sheet) in sheets.reversed() { parent.endSheet(sheet, returnCode: .cancel) }
    }

    /// Comes on the thread that has printed.
    @objc private nonisolated func didRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        DispatchQueue.main.async {
            self.whenDone?()
            self.whenDone = nil
        }
    }
}

/// Says that the pages of a long text are being made.
struct PrintProgress: View {
    let printer: Printer
    /// The one that this is in.
    let window: NotesModel.ID?

    var body: some View {
        if printer.isSlow, printer.window == window {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Preparing to print…").foregroundStyle(Color(nsColor: Palette.text))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(nsColor: Palette.panel), in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: Palette.line)) }
            .padding(24)
        }
    }
}

/// The File menu's Print….
struct PrintCommands: Commands {
    let printer: Printer

    var body: some Commands {
        CommandGroup(replacing: .printItem) {
            Button("Print…") { Task { await printer.print() } }
                .keyboardShortcut("p")
                .disabled(!printer.canPrint)
        }
    }
}
