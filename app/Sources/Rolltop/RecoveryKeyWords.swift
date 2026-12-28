import AppKit
import RolltopEditor
import SwiftUI

/// The words of a recovery key with their numbers, in columns that read downwards.
struct RecoveryKeyWords: View {
    private static let columns = 3

    let words: [String]
    let font: EditorFont
    let size: CGFloat

    var body: some View {
        let rows = (words.count + Self.columns - 1) / Self.columns
        HStack(alignment: .top, spacing: size) {
            ForEach(Array(stride(from: 0, to: words.count, by: max(rows, 1))), id: \.self) { start in
                VStack(alignment: .leading, spacing: size * 0.5) {
                    ForEach(start..<min(start + rows, words.count), id: \.self) { index in
                        HStack(alignment: .firstTextBaseline, spacing: size * 0.5) {
                            Text("\(index + 1)")
                                .foregroundStyle(Color(nsColor: Palette.secondaryText))
                                .monospacedDigit()
                                .frame(width: size * 1.4, alignment: .trailing)
                            Text(words[index]).fixedSize()
                        }
                        .accessibilityElement()
                        .accessibilityLabel("\(index + 1), \(words[index])")
                    }
                }
                .accessibilityElement(children: .contain)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(size)
        .background(Color(nsColor: Palette.panel), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: Palette.line)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recovery key")
    }
}

/// Copies and prints a recovery key. Nothing else may take the words out of memory.
@MainActor
enum RecoveryKeyOutput {
    /// Clipboard managers skip what has this type: http://nspasteboard.org
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static func copy(_ words: [String], to pasteboard: NSPasteboard) {
        // Not to the user's other devices.
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setString(words.joined(separator: " "), forType: .string)
        item.setString("", forType: concealed)
        pasteboard.writeObjects([item])
    }

    /// Shows the print panel.
    static func print(_ words: [String], over window: NSWindow?) {
        let info = NSPrintInfo()
        info.isVerticallyCentered = false
        let operation = NSPrintOperation(view: page(words, width: info.paperSize.width - info.leftMargin - info.rightMargin), printInfo: info)
        operation.jobTitle = "Rolltop recovery key"
        if let window {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
        }
    }

    /// What is printed: black on white, whatever the theme. It doesn't say whose key it
    /// is, because whoever finds the paper could use that.
    static func page(_ words: [String], width: CGFloat) -> NSView {
        let font = EditorFont.sourceSerif
        let text = NSMutableAttributedString(string: "Rolltop recovery key\n", attributes: [
            .font: font.font(.bold, size: 22), .foregroundColor: NSColor.black,
        ])
        let body = NSMutableParagraphStyle()
        body.paragraphSpacing = 18
        body.paragraphSpacingBefore = 6
        text.append(NSAttributedString(
            string: "With these \(words.count) words you can set a new password if you forget yours. You also need your name and address. Keep this page where only you can find it.\n",
            attributes: [.font: font.font(size: 12), .foregroundColor: NSColor.black, .paragraphStyle: body]
        ))
        let columns = 3
        let rows = (words.count + columns - 1) / columns
        let table = NSMutableParagraphStyle()
        table.tabStops = (0..<columns).flatMap { column in
            let left = width * CGFloat(column) / CGFloat(columns)
            return [NSTextTab(textAlignment: .right, location: left + 20), NSTextTab(textAlignment: .left, location: left + 30)]
        }
        table.paragraphSpacing = 10
        for row in 0..<rows {
            let line = stride(from: row, to: words.count, by: rows).map { "\t\($0 + 1)\t\(words[$0])" }.joined()
            text.append(NSAttributedString(string: line + "\n", attributes: [
                .font: font.font(size: 15), .foregroundColor: NSColor.black, .paragraphStyle: table,
            ]))
        }
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        view.appearance = NSAppearance(named: .aqua)
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textStorage?.setAttributedString(text)
        view.sizeToFit()
        return view
    }
}
