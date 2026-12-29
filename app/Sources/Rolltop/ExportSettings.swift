import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI
import UniformTypeIdentifiers

/// The part of Settings that exports everything to a .zip file.
struct ExportSettings: View {
    let model: ExportModel
    /// Warns that the file isn't encrypted. Returns whether to go on.
    var confirm: @MainActor () -> Bool = confirmExport
    /// Asks where to save the file. Nil if the user cancels.
    var chooseFile: @MainActor () -> URL? = chooseExportFile
    var showInFinder: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.isLocked {
                note("Your notes are locked. Unlock them to export them.")
            } else {
                switch model.state {
                case .exporting(let done, let total):
                    ProgressView(value: Double(done), total: Double(max(total, 1))) { Text("Exporting…") }
                    Button("Cancel") { model.cancel() }
                case .finished(let summary, let file):
                    Text(Self.text(for: summary, file: file))
                        .textSelection(.enabled)
                    HStack {
                        Button("Show in Finder") { showInFinder(file) }
                        exportButton("Export Again…")
                    }
                case .failed(let message):
                    Text(message)
                        .textSelection(.enabled)
                    exportButton("Try Again…")
                case .idle:
                    note("Saves all notes, letters and drafts as Markdown files in one .zip file, which isn’t encrypted.")
                    exportButton("Export Everything…")
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(Color(nsColor: Palette.secondaryText))
    }

    private func exportButton(_ title: String) -> some View {
        Button(title) {
            guard confirm(), let file = chooseFile() else { return }
            Task { await model.export(to: file) }
        }
        .disabled(!model.canExport)
    }

    static func text(for summary: ExportSummary, file: URL) -> String {
        let notes = summary.notes == 1 ? "1 note" : "\(summary.notes) notes"
        let letters = summary.letters == 1 ? "1 letter" : "\(summary.letters) letters"
        let what = summary.letters == 0 ? notes : "\(notes) and \(letters)"
        let done = "Exported \(what) to “\(file.lastPathComponent)”. The file isn’t encrypted."
        switch summary.unreadable {
        case 0: return done
        case 1: return "\(done) 1 damaged item couldn’t be read and isn’t in it."
        default: return "\(done) \(summary.unreadable) damaged items couldn’t be read and aren’t in it."
        }
    }
}

/// What the user has to know before an export.
@MainActor
func exportWarning() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "The exported file isn’t encrypted"
    alert.informativeText = """
        Anyone who gets the file can read all your notes, letters and drafts. Keep it somewhere safe, and delete it when you no longer need it.

        It contains your notes in their folders, the letters in your Inbox and in Sent, and your drafts. Letters that are waiting to be sent are in it too, also those of an account that was signed out of on this Mac.

        It doesn’t contain your account, your keys, your contacts’ keys or your settings, so it isn’t a complete backup of Rolltop.
        """
    alert.addButton(withTitle: "Export…")
    alert.addButton(withTitle: "Cancel")
    return alert
}

@MainActor
private func confirmExport() -> Bool { exportWarning().runModal() == .alertFirstButtonReturn }

@MainActor
private func chooseExportFile() -> URL? {
    let panel = NSSavePanel()
    panel.title = "Export Everything"
    panel.prompt = "Export"
    panel.nameFieldStringValue = ExportModel.suggestedName()
    panel.allowedContentTypes = [.zip]
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    return panel.runModal() == .OK ? panel.url : nil
}
