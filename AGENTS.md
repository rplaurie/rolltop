# Instructions for agents

[README.md](README.md) says how to build, run and test Rolltop.

## Keep the app fast

Rolltop has to feel instant. That is a feature like any other: a change that makes the app slower is a bug, even if all other tests pass.

The main thread draws the window and answers every key and click, so what counts is how long it is busy without a break. Aim for these times in a vault with 5,000 notes:

| Action | Goal |
| --- | --- |
| Typing, arrow keys, scrolling | 8 ms, one frame at 120 Hz |
| Saving while the user types | 16 ms |
| Opening or closing a note, choosing a folder, searching | 50 ms |
| Anything that can take longer | Runs off the main thread, and the window shows at once that it has begun |

The limits in the tests are higher than these goals, because they have to hold on a Mac that is doing other things too. A few actions don't reach their goal yet. Don't add to those.

### Check it

Run `scripts/test-performance.sh` after changing anything in `app/Sources` or `core/rolltop-vault`, `core/rolltop-ffi` or `scripts/build-core.sh`. To run only some of it, add the name of a test, such as `writing`.

- Compare with the numbers from before your change, not only with the limits. Run it on both versions, one right after the other, because the times depend on what else the Mac is doing.
- If something got slower, find out why with `sample <pid>` while the test runs, and fix that. Never raise a limit, or make a test do less, to get it to pass. If a slowdown is worth it, tell the user the numbers and let them decide.
- If you add something that people do often, or that goes through all notes, add a measurement to `app/Tests/RolltopTests/Performance/PerformanceTests.swift`.
- Never measure with the app itself: every build of it, also a debug build, opens the user's real vault and Keychain. The tests make their own vault.

### Rules

**Main thread**

- No network, password hashing, Keychain questions or opening of a vault there. Use the pattern of `AppModel.openInBackground`.
- Show the result of a click or key first. Saving, syncing and reloading come after it.
- What happens on each key press must not take longer in a longer note or a bigger vault. Restyle only the edited paragraphs, and save after a pause.

**SwiftUI**

- A view that goes through all notes must not read anything that changes often, such as the highlight, the open note or the search text. The row, or a small view of its own like `HighlightReveal`, reads that.
- Don't give `ForEach`, `onChange` or a view's properties a long array to compare. Compare a number that goes up with each change, like `NotesModel.listChanges`.
- Don't set an `@Observable` property to the value it already has. That redraws everything that reads it.
- The body of a row in a lazy list must be one view, such as a stack. With an `if` at the top, SwiftUI makes all rows to count their views, and keeps them. See `LetterRow`.
- Don't sort, filter, format dates or make fonts for all notes in `body`. Lists are lazy: do it in the row.
- Don't let toolbar items come and go with the open note. Adding their views took longer than all the rest of opening a note. See `MainWindow.toolbar`.

**The editor**

- The text view has only what shows, without marks. `MarkdownDocument` has the Markdown. Make every edit through it, and use its places (`sourcePlace`, `shownPlace`) to go from one to the other. Test new edits in `RandomEdits`.
- Don't read, compare or search `NSTextView.string` as a Swift `String`. It is AppKit's, and Swift goes through it character by character. Use `MarkdownTextView.nativeText` with `isIdentical(to:)`, or the `NSString` for ranges.
- Don't lay out the whole document (`ensureLayout(for: documentRange)`). Lay out what is visible.
- Get fonts from `EditorFont`, which keeps them.
- Anyone can send a letter of a megabyte. For each mark or character, never go through the rest of the line again. Add new syntax to the patterns in `LongLineTests`.

**The core**

- Each call from Swift copies its arguments and its result. Ask for everything in one call, not once per note, and don't ask for the bodies of notes to show a list.
- Searches and lists must not decrypt or read from the database. They use what `Vault` keeps in memory.
- In Swift, sort indices or keys instead of `Entry` values, which are big to move.

**Motion**

- Something has to change as soon as the mouse button goes down, as in `RowButtonStyle`.
- Animations take 0.2 seconds, 0.3 at most, and never make the user wait: the next click or key works while they run. Leave them out if the user has turned on Reduce Motion.
- Animate position and opacity. Don't lay out text again in every frame.

## Keep the app secure

This app is for people to write their thoughts openly and honestly, which requires security. All data must be encrypted, at rest and in transit. All backup and sharing features must be extremely secure. The server should never be able to have any access to the contents of user data.
