import Foundation
import Observation
import RolltopCore
import System

/// Exports all notes and letters to a .zip file, and says how that goes. `Exporter` has what
/// is in the file.
@MainActor
@Observable
public final class ExportModel {
    public enum State: Equatable {
        case idle
        /// `total` is 0 until it is known.
        case exporting(done: Int, total: Int)
        case finished(ExportSummary, URL)
        case failed(String)
    }

    public private(set) var state = State.idle

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let composers: LetterComposers
    @ObservationIgnored private var task: Task<ExportSummary, any Error>?
    @ObservationIgnored private var partial: PartialFile?

    public init(app: AppModel, composers: LetterComposers) {
        self.app = app
        self.composers = composers
    }

    public var isLocked: Bool { app.lockedName != nil }
    public var isExporting: Bool { if case .exporting = state { true } else { false } }
    /// Whether there are open notes to export, and no export is running.
    public var canExport: Bool { app.notes != nil && !isExporting }

    /// What to call the file.
    public static func suggestedName(on date: Date = .now) -> String { Exporter.folderName(on: date) + ".zip" }

    /// Saves what the user has typed, then writes everything to `destination`. Replaces a file
    /// there, but only once the new one is complete.
    public func export(to destination: URL) async {
        guard !isExporting else { return }
        guard app.notes != nil, let vault = app.vault else {
            state = .failed(Self.message(for: .closed))
            return
        }
        if let unsaved = app.save() {
            state = .failed("Your open note couldn’t be saved, so nothing was exported. \(unsaved.saveFailure ?? "")")
            return
        }
        if let unsaved = composers.save() {
            state = .failed("Your letter couldn’t be kept as a draft, so nothing was exported. \(unsaved.saveFailure ?? "")")
            return
        }
        state = .exporting(done: 0, total: 0)
        let contents = app.contents(vault)
        let partial = PartialFile()
        // Only the latest one matters, so a slow window doesn't fall behind.
        let (reports, continuation) = AsyncStream.makeStream(of: Exporter.Progress.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            return try Exporter.export(
                contents, unsent: { try unsentLetters(vault: vault) }, to: destination, by: partial
            ) { continuation.yield($0) }
        }
        self.task = task
        self.partial = partial
        for await report in reports { state = .exporting(done: report.done, total: report.total) }
        do {
            state = .finished(try await task.value, destination)
        } catch let failure as ExportFailure {
            state = .failed(Self.message(for: failure, destination: destination))
        } catch {
            state = .idle
        }
        self.task = nil
        self.partial = nil
    }

    /// Stops the export and deletes what it has written.
    public func cancel() { task?.cancel() }

    /// The same when the app quits, which doesn't wait for the export to notice.
    public func stopBeforeQuitting() {
        task?.cancel()
        partial?.discard()
    }

    static func message(for failure: ExportFailure, destination: URL? = nil) -> String {
        let folder = destination.map { "“\($0.deletingLastPathComponent().lastPathComponent)”" } ?? "that folder"
        switch failure {
        case .closed:
            return "Your notes were closed or locked before the export was complete, so nothing was exported. Try again once they’re open."
        case .vault(let error):
            return "Your notes couldn’t be read, so nothing was exported. \(NotesModel.describe(error))"
        case .disk(.noSpace), .disk(.diskQuotaExceeded):
            return "There isn’t enough free space for the export, so nothing was exported. Free up some space or choose another disk, then try again."
        case .disk(.permissionDenied), .disk(.notPermitted), .disk(.readOnlyFileSystem):
            return "Rolltop isn’t allowed to save in \(folder), so nothing was exported. Choose another folder."
        case .disk(.noSuchFileOrDirectory):
            return "\(destination == nil ? "That folder" : folder) isn’t there any more, so nothing was exported. Choose another folder."
        case .disk(let error):
            return "The file couldn’t be written, so nothing was exported: \(error.localizedDescription)."
        case .tooLarge:
            return "Your notes and letters are more than the 4 GB that fit in a .zip file, so nothing was exported."
        case .other(let reason):
            return "Nothing was exported. \(reason)"
        }
    }
}
