import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The open letter, in the user's own font and size. It can't be changed.
struct LetterPane: View {
    let open: MailboxModel.OpenLetter
    let mailbox: MailboxModel
    let parts: LetterParts
    let style: EditorStyle
    var controller: MarkdownEditorController?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            header
            MarkdownEditor(
                text: .constant(open.body), style: letterStyle, controller: controller, takesFocus: true, isEditable: false
            )
            .id(open.row.id)
        }
        .background(Color(nsColor: Palette.paper))
    }

    private var letterStyle: EditorStyle {
        var style = style
        style.verticalInset = 24
        return style
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: size * 0.4) {
                        Text(person(open.row) ?? "").foregroundStyle(Color(nsColor: Palette.text))
                        if open.row.isFirstFromSender { FirstLetterMark(size: size * 0.85) }
                    }
                    if let address = open.writersAddress {
                        // Others choose their addresses, so nothing in them is Markdown.
                        Text(verbatim: address)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Their address: \(address)")
                    }
                }
                Spacer(minLength: 0)
                Text(NoteDates().description(of: open.row))
            }
            ForEach(remarks, id: \.self) { remark in
                Text(remark)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color(nsColor: Palette.text))
                    .padding(size * 0.7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: Palette.warning), in: RoundedRectangle(cornerRadius: 8))
            }
            if case .waiting = open.row {
                HStack(spacing: 8) {
                    LetterButtons(row: open.row, mailbox: mailbox, actions: LetterActions(parts: parts, openWindow: openWindow))
                }
            }
            Divider().overlay(Color(nsColor: Palette.line)).padding(.top, size * 0.4)
        }
        .font(Font(style.typeface.font(size: size)))
        .foregroundStyle(Color(nsColor: Palette.secondaryText))
        .textSelection(.enabled)
        .frame(maxWidth: style.textWidth)
        .padding(.horizontal, style.minimumHorizontalInset + 5)
        .padding(.top, 24)
    }

    private var size: CGFloat { max(style.textSize - 3, 11) }

    private var remarks: [String] {
        switch open.row {
        case .letter(let letter) where letter.fromRemovedMac:
            ["This was sent from a Mac that \(letter.name.isEmpty ? "the sender" : letter.name) has since removed. It may be from before that, or from whoever has that Mac now."]
        case .letter, .draft: []
        case .waiting(let letter): [parts.letters.status(of: letter)]
        }
    }
}

/// Stands after the name of someone who has never written before, and whom the user hadn't written to.
struct FirstLetterMark: View {
    static let meaning = "This is your first letter from this sender"
    let size: CGFloat

    var body: some View {
        Image(systemName: "info.circle")
            .font(.system(size: size))
            .foregroundStyle(Color(nsColor: Palette.secondaryText))
            .help(Self.meaning)
            .accessibilityLabel(Self.meaning)
    }
}
