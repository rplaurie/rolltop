import AppKit
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Rolltop's part of the print panel.
struct PrintOptionsView: View {
    @Bindable var settings: PrintSettings

    var body: some View {
        Form {
            Picker("Title", selection: $settings.options.title) {
                ForEach(PrintOptions.Title.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            Toggle("Page numbers", isOn: $settings.options.hasPageNumbers)
            Group {
                Picker("Place", selection: $settings.options.numberEdge) {
                    ForEach(PrintOptions.Edge.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                Picker("Side", selection: $settings.options.numberAlignment) {
                    ForEach(PrintOptions.Alignment.allCases, id: \.self) { Text($0.name).tag($0) }
                }
            }
            .pickerStyle(.segmented)
            .disabled(!settings.options.hasPageNumbers)
        }
        .padding(16)
        .frame(width: 340)
        .fixedSize()
    }
}

extension PrintOptions.Title {
    var name: String {
        switch self {
        case .off: "Off"
        case .firstPage: "On first page"
        case .header: "Header on all pages"
        }
    }
}

extension PrintOptions.Edge {
    var name: String {
        switch self {
        case .header: "Header"
        case .footer: "Footer"
        }
    }
}

extension PrintOptions.Alignment {
    var name: String {
        switch self {
        case .left: "Left"
        case .center: "Center"
        case .right: "Right"
        }
    }
}

/// Puts `PrintOptionsView` in the print panel, whose preview follows it at once.
final class PrintOptionsController: NSViewController, NSPrintPanelAccessorizing {
    private let settings: PrintSettings
    /// Goes up with each change. The panel watches it.
    @objc private(set) dynamic var changes = 0

    init(settings: PrintSettings, job: PrintJob) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
        title = "Rolltop"
        settings.onChange = { [weak self] in
            job.options = $0
            self?.changes += 1
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used") }

    override func loadView() {
        let view = NSHostingView(rootView: PrintOptionsView(settings: settings))
        view.frame.size = view.fittingSize
        self.view = view
    }

    func keyPathsForValuesAffectingPreview() -> Set<String> { [#keyPath(changes)] }

    @objc class func keyPathsForValuesAffectingLocalizedSummaryItems() -> Set<String> { [#keyPath(changes)] }

    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        let options = settings.options
        let numbers = options.hasPageNumbers ? "\(options.numberEdge.name), \(options.numberAlignment.name.lowercased())" : "Off"
        return [("Title", options.title.name), ("Page numbers", numbers)].map { [.itemName: $0, .itemDescription: $1] }
    }
}
