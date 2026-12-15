import AppKit

// Standalone check: compile with ExactWhisper/System/{ClipboardPaste,InsertionTarget}.swift.
// All clipboard mutations use a disposable pasteboard, not the user's clipboard.
@main
@MainActor
struct ClipboardPasteChecks {
    static func main() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rich = NSPasteboardItem()
        rich.setString("Original", forType: .string)
        rich.setString("{\\rtf1\\ansi Original}", forType: .rtf)
        let attachment = NSPasteboardItem()
        attachment.setString("file:///tmp/exactwhisper-clipboard-test", forType: .fileURL)
        precondition(board.writeObjects([rich, attachment]))
        let before = contents(board)
        precondition(before.count == 2 && before[0][.string] != nil && before[0][.rtf] != nil && before[1][.fileURL] != nil)

        var posted = 0
        let pasted = await ClipboardPaste.perform("Temporary", on: board, settle: .zero, verify: { true }) {
            checkStagedTranscript("Temporary", on: board)
            posted += 1
            return true
        }
        precondition(pasted.posted && posted == 1 && contents(board) == before)

        let startCount = board.changeCount
        let rejected = await ClipboardPaste.perform("Refuse", on: board, settle: .zero, verify: { false }) {
            preconditionFailure("Posted without a verified target")
        }
        precondition(rejected == .notPosted && board.changeCount == startCount)

        var checks = 0
        let moved = await ClipboardPaste.perform("Refuse", on: board, settle: .zero, verify: {
            checks += 1
            return checks == 1
        }) {
            preconditionFailure("Posted after target focus changed")
        }
        precondition(moved == .notPosted && checks == 2 && contents(board) == before)

        let lastMomentRejection = await ClipboardPaste.perform("Refuse", on: board, settle: .zero, verify: { true }) {
            checkStagedTranscript("Refuse", on: board)
            return false
        }
        precondition(lastMomentRejection == .notPosted && contents(board) == before)

        let newCopy = await ClipboardPaste.perform("Temporary", on: board, settle: .zero, verify: { true }) {
            board.clearContents()
            precondition(board.setString("User copy", forType: .string))
            return true
        }
        precondition(newCopy.posted && board.string(forType: .string) == "User copy")

        let onQuit = await ClipboardPaste.perform("Temporary", on: board, settle: .milliseconds(5), verify: { true }) {
            NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
            precondition(board.string(forType: .string) == "User copy")
            return true
        }
        precondition(onQuit.posted && board.string(forType: .string) == "User copy")

        for marker in ["com.apple.pasteboard.promised-file-content-type", "org.nspasteboard.ConcealedType"] {
            let item = NSPasteboardItem()
            let type = NSPasteboard.PasteboardType(marker)
            item.setString("Protected fixture", forType: type)
            board.clearContents()
            precondition(board.writeObjects([item]))
            let protectedCount = board.changeCount
            let unsupported = await ClipboardPaste.perform("Temporary", on: board, settle: .zero, verify: { true }) {
                preconditionFailure("Posted without a safe clipboard snapshot")
            }
            precondition(unsupported == .clipboardCannotBePreserved && board.changeCount == protectedCount)
            precondition(board.pasteboardItems?.first?.string(forType: type) == "Protected fixture")
        }

        board.clearContents()
        let empty = await ClipboardPaste.perform("Temporary", on: board, settle: .zero, verify: { true }) {
            precondition(board.string(forType: .string) == "Temporary")
            return true
        }
        precondition(empty.posted && board.pasteboardItems?.isEmpty == true)
        checkRestoreFailure(on: board)

        precondition(TextInsertion.isSingleLineTerminalText("ExactWhisper – Türkçe"))
        for unsafe in ["one\ntwo", "one\rtwo", "one\ttwo", "one\u{0085}two", "one\u{2028}two", "\u{001B}[200~"] {
            precondition(!TextInsertion.isSingleLineTerminalText(unsafe))
        }
        checkPasteShortcutGuard()
        print("Clipboard markers and restoration, Command–V protection, and terminal text checks passed.")
    }

    private static func checkRestoreFailure(on board: NSPasteboard) {
        let stagedCount = board.clearContents()
        precondition(board.setString("Temporary", forType: .string))
        let restored = ClipboardPaste.restoreClipboard(on: board, stagedCount: stagedCount, wasEmpty: false) {
            precondition(board.pasteboardItems?.isEmpty == true)
            return false // Simulate an AppKit restore write failure after clearing the transcript.
        }
        precondition(!restored && board.pasteboardItems?.isEmpty == true)

        let oldCount = board.clearContents()
        board.clearContents()
        precondition(board.setString("New copy", forType: .string))
        let preserved = ClipboardPaste.restoreClipboard(on: board, stagedCount: oldCount, wasEmpty: false) {
            preconditionFailure("Attempted to restore over a new copy")
        }
        precondition(preserved && board.string(forType: .string) == "New copy")
    }

    private static func checkStagedTranscript(_ text: String, on board: NSPasteboard) {
        guard let items = board.pasteboardItems, items.count == 1 else {
            preconditionFailure("Expected one staged transcript item")
        }
        precondition(board.string(forType: .string) == text)
        precondition(items[0].types.contains(.init("org.nspasteboard.TransientType")))
        precondition(items[0].types.contains(.init("org.nspasteboard.AutoGeneratedType")))
    }

    private static func checkPasteShortcutGuard() {
        // Exercise the filter without installing a system event tap or posting keystrokes.
        let key = TextInsertion.pasteKeyCode()
        let protection = PasteShortcutGuard(key: key)
        let dictation = TextInsertion.makePasteEvents(keyCode: key)!
        protection.tag(dictation)
        for event in dictation {
            let tag = event.getIntegerValueField(.eventSourceUserData)
            precondition(tag != 0 && !protection.handle(event.type, code: key, flags: event.flags, tag: tag))
        }
        precondition(!protection.handle(.keyDown, code: key, flags: []))
        precondition(!protection.handle(.keyDown, code: key, flags: [.maskCommand, .maskShift]))
        precondition(!protection.handle(.keyDown, code: key ^ 1, flags: .maskCommand))
        precondition(protection.handle(.keyDown, code: key, flags: .maskCommand))
        precondition(protection.handle(.keyDown, code: key, flags: .maskCommand, repeated: true))
        precondition(protection.handle(.keyUp, code: key, flags: []))
        precondition(!protection.handle(.keyUp, code: key, flags: []))
    }

    private static func contents(_ board: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (board.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.map { ($0, item.data(forType: $0)!) })
        }
    }
}
