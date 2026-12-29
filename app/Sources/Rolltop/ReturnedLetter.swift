import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// Says that a letter couldn't be sent, which can be long after the user sent it. It is above
/// everything in the main pane, and doesn't take the keyboard from what the user is doing.
struct ReturnedLetter: View {
    let letters: LettersModel
    let settings: AppearanceSettings
    let reopen: (WaitingLetter) -> Void
    let showSent: () -> Void

    var body: some View {
        if let letter = letters.returned {
            VStack(alignment: .leading, spacing: 8) {
                Text("Your letter to “\(name(of: letter))”").font(Font(settings.font.font(.bold, size: 14)))
                Text(letters.status(of: letter)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if letter.status == .noSuchPerson {
                        Button("Change Name or Address…") { reopen(letter) }
                    } else {
                        Button("Show Sent") {
                            letters.dismissReturned(letter.id)
                            showSent()
                        }
                    }
                    Button("Not Now") { letters.dismissReturned(letter.id) }
                }
            }
            .font(Font(settings.font.font(size: 14)))
            .foregroundStyle(Color(nsColor: Palette.text))
            .padding(12)
            .frame(maxWidth: 340, alignment: .leading)
            .background(Color(nsColor: Palette.warning), in: RoundedRectangle(cornerRadius: 10))
            .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
            .padding(LetterBar.margin)
            .accessibilityElement(children: .contain)
            .onChange(of: letter.id, initial: true) {
                AccessibilityNotification.Announcement("Your letter to \(name(of: letter)). \(letters.status(of: letter))").post()
            }
        }
    }

    private func name(of letter: WaitingLetter) -> String {
        letter.recipientName.isEmpty ? "someone without a name" : letter.recipientName
    }
}
