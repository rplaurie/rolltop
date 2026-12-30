import RolltopCore
import RolltopEditor
import RolltopNotes
import SwiftUI

/// The lines of the Account tab that say how much the account stores and has sent. Nothing
/// without an account, or if the server is too old to say.
///
/// They take up their place at once, so that the window doesn't grow when the server answers.
struct UsageSettings: View {
    let model: UsageModel

    var body: some View {
        if let state = model.state, state != .unsupported {
            LabeledContent("Storage") { UsageRow(label: "Storage used", state: state, line: UsageLine.storage) }
                .padding(.top, 12)
            LabeledContent("Letters") { UsageRow(label: "Letters sent", state: state, line: UsageLine.letters) }
                .padding(.top, 12)
        }
    }
}

struct UsageRow: View {
    /// For VoiceOver.
    let label: String
    let state: UsageModel.State
    let line: (AccountUsage) -> UsageLine

    /// As long as what most accounts get to see.
    private static let placeholder = AccountUsage(
        storage: AccountStorage(used: 0, limit: 2_000_000, limitGrowsInSeconds: nil, serverIsFull: false),
        storageGrowth: AccountStorageGrowth(perDay: 1_000_000, upTo: 100_000_000),
        letterBytes: AccountAllowance(used: 0, limit: 12_000_000),
        letters: AccountAllowance(used: 0, limit: 120)
    )

    var body: some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(spoken)
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .asking: lines(line(Self.placeholder), trouble: nil, isKnown: false)
        case .known(let usage, let trouble): lines(line(usage), trouble: trouble, isKnown: true)
        case .unknown(let trouble): note(trouble.message)
        case .unsupported: EmptyView()
        }
    }

    /// What VoiceOver reads after the label.
    var spoken: String {
        switch state {
        case .asking: return "Loading"
        case .known(let usage, let trouble):
            let line = line(usage)
            return ["\(line.amount).", line.note, trouble?.messageForOldNumbers].compactMap(\.self).joined(separator: " ")
        case .unknown(let trouble): return trouble.message
        case .unsupported: return ""
        }
    }

    /// The bar is there at once, and the words once they are known.
    private func lines(_ line: UsageLine, trouble: UsageModel.Trouble?, isKnown: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(line.amount)
                .monospacedDigit()
                .opacity(isKnown ? 1 : 0)
            UsageBar(share: isKnown ? line.share : 0, isLow: line.isLow)
            VStack(alignment: .leading, spacing: 2) {
                note(line.note)
                if let trouble { note(trouble.messageForOldNumbers) }
            }
            .opacity(isKnown ? 1 : 0)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(Color(nsColor: Palette.secondaryText))
    }
}

/// A thin bar. What it shows is always next to it in words.
private struct UsageBar: View {
    let share: Double
    let isLow: Bool

    var body: some View {
        Capsule()
            .fill(Color(nsColor: Palette.line))
            .overlay {
                GeometryReader { bar in
                    // Something is used, so something shows.
                    Capsule()
                        .fill(Color(nsColor: isLow ? Palette.misspelling : Palette.syntax))
                        .frame(width: share > 0 ? max(bar.size.width * share, bar.size.height) : 0)
                }
            }
            .frame(height: 4)
    }
}

extension View {
    /// Asks the server how much is used: at once, when someone else signs in, and when the user
    /// comes back to the window.
    func asksForUsage(_ model: UsageModel) -> some View { modifier(AsksForUsage(model: model)) }
}

private struct AsksForUsage: ViewModifier {
    let model: UsageModel
    @Environment(\.appearsActive) private var isActive

    func body(content: Content) -> some View {
        content
            .task(id: model.subject) { await model.refresh() }
            .onChange(of: isActive) {
                if isActive { Task { await model.refresh() } }
            }
    }
}

extension UsageModel.Trouble {
    var message: String {
        switch self {
        case .offline: "Not known while you’re offline."
        case .sessionEnded: "Sign in again to see this."
        case .other: "Not known right now."
        }
    }

    var messageForOldNumbers: String {
        switch self {
        case .offline: "You’re offline, so this is from earlier."
        case .sessionEnded: "This is from earlier. Sign in again to see what it is now."
        case .other: "This is from earlier."
        }
    }
}
