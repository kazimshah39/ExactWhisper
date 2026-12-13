import ApplicationServices
import Carbon.HIToolbox

// Headless checks: no pasted keys, Accessibility prompt, or general clipboard access.
@main @MainActor
struct InsertionPolicyChecks {
    static func main() {
        typealias Target = InsertionTarget
        precondition(Target.chooseMethod(role: kAXTextFieldRole, exactField: true, selectedTextWritable: true,
                                         surface: .native, visible: true) == .selectedText)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: true, exactField: true, valueWritable: true,
                                         surface: .native, visible: true) == .paste)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, exactField: true, valueWritable: true,
                                         surface: .native, visible: true) == .paste)
        // Chromium can accept an AX write and leave the editor unchanged.
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: true, exactField: true, selectedTextWritable: true,
                                         valueWritable: true, surface: .web, visible: true) == .fallbackPaste)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, exactField: true, selectedTextWritable: true,
                                         surface: .web, visible: true) == .fallbackPaste)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: true, exactField: true,
                                         surface: .web, visible: false) == .fallbackPaste)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: true, exactField: false,
                                         surface: .web, visible: true) == .fallbackPaste)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: true, exactField: true,
                                         surface: .web, visible: true, terminal: true) == .terminalPaste)
        precondition(Target.chooseMethod(role: kAXTextFieldRole, subrole: kAXSecureTextFieldSubrole, editable: true,
                                         exactField: true, surface: .web, visible: true) == nil)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: true, exactField: true, selectedTextWritable: true,
                                         surface: .unknown, visible: true) == .fallbackPaste)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, exactField: true, selectedTextWritable: true,
                                         surface: .native, visible: false) == .fallbackPaste)
        precondition(Target.chooseMethod(role: kAXTextFieldRole, selectedTextWritable: true,
                                         surface: .native, visible: true) == .fallbackPaste)
        for role in [nil, kAXWindowRole, kAXGroupRole, "AXWebArea", kAXCellRole, kAXTextAreaRole] {
            precondition(Target.chooseMethod(role: role) == .fallbackPaste)
        }
        for role in [kAXButtonRole, kAXMenuItemRole, kAXStaticTextRole, kAXSecureTextFieldSubrole] {
            precondition(Target.chooseMethod(role: role, exactField: true, valueWritable: true) == nil)
        }
        precondition(Target.chooseMethod(role: kAXTextFieldRole, subrole: kAXSecureTextFieldSubrole) == nil)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, enabled: false) == nil)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: false) == nil)
        precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: false, exactField: true, terminal: true) == .terminalPaste)
        for id in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm",
                   "org.alacritty", "net.kovidgoyal.kitty", "dev.warp.Warp-Stable", "dev.warp.Warp-Preview"] {
            let terminal = Target.isTerminal(bundleIdentifier: id, role: kAXTextAreaRole)
            // A visible writable AX control in a terminal must not take the direct write path.
            for exactField in [true, false] {
                let method = Target.chooseMethod(role: kAXTextAreaRole, exactField: exactField, selectedTextWritable: true,
                                                 surface: .native, visible: true, terminal: terminal)
                precondition(method == (exactField ? .terminalPaste : .fallbackPaste) && method?.requiresSingleLine == true)
            }
        }
        precondition(Target.isTerminal(bundleIdentifier: nil, role: "AXTerminal"))
        precondition(Target.isTerminal(bundleIdentifier: nil, role: kAXTextAreaRole, subrole: "AXTerminal"))
        precondition(!Target.isTerminal(bundleIdentifier: "com.apple.TextEdit", role: kAXTextAreaRole))
        precondition(Target.Method.terminalPaste.requiresSingleLine && Target.Method.fallbackPaste.requiresSingleLine)
        precondition(!Target.Method.selectedText.requiresSingleLine && !Target.Method.paste.requiresSingleLine)

        func fallback(_ purpose: Target.Purpose, window: Bool = true, child: Bool = false, element: Bool = false,
                      marker: Bool = false, modal: Bool = false) -> Bool {
            Target.allowsFallback(purpose, hasWindow: window, hasFocusedChild: child, hasFocusedElement: element,
                                  hasWindowMarker: marker, modal: modal)
        }
        precondition(fallback(.automatic, child: true, element: true) && fallback(.automatic, marker: true))
        precondition(!fallback(.automatic) && !fallback(.automatic, window: false, child: true, element: true))
        precondition(fallback(.explicit) && fallback(.explicit, window: false, child: true, element: true))
        precondition(!fallback(.explicit, window: false))
        precondition(!fallback(.automatic, marker: true, modal: true) && !fallback(.explicit, modal: true))
        let stopped = Target.Interaction(keys: 41, clicks: [2, 5, 7])
        precondition(stopped == .init(keys: 41, clicks: [2, 5, 7]))
        precondition(stopped != .init(keys: 42, clicks: stopped.clicks))
        for button in stopped.clicks.indices {
            var clicks = stopped.clicks
            clicks[button] += 1
            precondition(stopped != .init(keys: stopped.keys, clicks: clicks))
        }
        precondition(TextInsertion.isSingleLineTerminalText("Rune: ü"))
        for unsafe in ["a\nb", "a\rb", "a\u{2028}b", "a\u{1B}b", "a\tb"] {
            precondition(!TextInsertion.isSingleLineTerminalText(unsafe))
        }
        let key = CGKeyCode(kVK_ANSI_V)
        precondition(TextInsertion.isStandardPasteChord(keyCode: UInt32(key), modifiers: UInt32(cmdKey), pasteKey: key))
        precondition(!TextInsertion.isStandardPasteChord(keyCode: UInt32(key), modifiers: UInt32(cmdKey | shiftKey), pasteKey: key))
        precondition(!TextInsertion.isStandardPasteChord(keyCode: UInt32(key), modifiers: UInt32(cmdKey), pasteKey: 1))
        guard let events = TextInsertion.makePasteEvents(keyCode: key), events.map(\.type) == [.keyDown, .keyUp] else {
            preconditionFailure("Expected one paste key pair")
        }
        for event in events {
            precondition(event.flags.rawValue == CGEventFlags.maskCommand.rawValue | 0x0008)
            precondition(event.getIntegerValueField(.keyboardEventKeycode) == Int64(key))
        }
        correctionDocument()
        correctionSpan()
        print("Insertion policy passed: target safety, clipboard paste events, and verified correction reads.")
    }

    private static func correctionDocument() {
        typealias Document = InsertionTarget.CorrectionDocument
        let field = AXUIElementCreateApplication(100)
        let area = AXUIElementCreateApplication(101)
        let otherArea = AXUIElementCreateApplication(102)
        let url = URL(string: "https://example.test/one")!
        let otherURL = URL(string: "https://example.test/two")!
        func native(_ marker: String??) -> Document? {
            Document(surface: .native, nativeMarker: marker, webArea: nil, webURL: nil)
        }
        func web(_ area: AXUIElement?, _ url: URL?) -> Document? {
            Document(surface: .web, nativeMarker: nil, webArea: area, webURL: url)
        }
        let missing = native(.some(nil))
        let failed = native(nil)
        let empty = native(.some("  "))
        let saved = native(.some("file:///tmp/one.txt"))
        let moved = native(.some("file:///tmp/two.txt"))
        let page = web(area, url)
        precondition(missing == .focusedNativeField && empty == .focusedNativeField)
        precondition(failed == nil && native(.some("Untitled")) == nil)
        precondition(saved != nil && page != nil)
        precondition(web(nil, url) == nil && web(area, nil) == nil)
        precondition(web(area, URL(string: "about:blank")) == nil)
        precondition(Document(surface: .unknown, nativeMarker: .some("file:///tmp/one.txt"), webArea: area, webURL: url) == nil)
        let span = CorrectionSpan(field: "", selection: NSRange(location: 0, length: 0), inserted: "Jon")!

        func check(_ initial: Document?, _ current: Document?, focused: Bool = false,
                   afterRead: Document? = nil, succeeds: Bool = false, reads expectedReads: Int) {
            var reads = 0
            let probe = CorrectionProbe(processID: 100, element: field, span: span, isFocused: { focused }, canReadFinalEdit: {
                initial?.permitsRead(current: reads == 0 ? current : afterRead ?? current, focused: focused) == true
            })
            let result = probe.readFinalEdit { _ in
                reads += 1
                return "John" // A matching hash alone must not authorize this read.
            }
            precondition(reads == expectedReads && result == (succeeds ? "John" : nil))
        }

        check(missing, missing, reads: 0)
        check(failed, failed, reads: 0)
        check(empty, empty, reads: 0)
        check(missing, missing, focused: true, succeeds: true, reads: 1)
        check(missing, failed, focused: true, reads: 0)
        check(saved, saved, succeeds: true, reads: 1)
        check(saved, missing, reads: 0)
        check(saved, failed, reads: 0)
        check(saved, moved, reads: 0)
        check(saved, saved, afterRead: moved, reads: 1)
        check(page, web(area, url), succeeds: true, reads: 1)
        check(page, web(otherArea, url), reads: 0)
        check(page, web(area, otherURL), reads: 0)
        check(page, web(area, nil), focused: true, reads: 0)
    }

    private static func correctionSpan() {
        let original = "👨‍👩‍👧 Jon | replace | café"
        let selection = (original as NSString).range(of: "replace")
        guard let span = CorrectionSpan(field: original, selection: selection, inserted: "Ask Jon tomorrow.") else {
            preconditionFailure("A valid UTF-16 selection must be supported")
        }
        let pasted = "👨‍👩‍👧 Jon | Ask Jon tomorrow. | café"
        let caret = NSRange(location: selection.location + "Ask Jon tomorrow.".utf16.count, length: 0)
        precondition(span.verifiesInsertion(field: pasted, selection: caret))
        precondition(!span.verifiesInsertion(field: original, selection: caret))
        precondition(!span.verifiesInsertion(field: pasted, selection: selection))
        precondition(span.editedText(in: "👨‍👩‍👧 Jon | Ask John tomorrow. | café") == "Ask John tomorrow.")
        precondition(span.editedText(in: "👨‍👩‍👧 Jane | Ask Jon tomorrow. | café") == nil)
        precondition(span.editedText(in: "👨‍👩‍👧 Jon | Ask John tomorrow. | cafe") == nil)
        precondition(span.editedText(in: pasted) == span.inserted) // Undo restores the baseline.
        precondition(CorrectionSpan(field: original, selection: NSRange(location: 1, length: 0), inserted: "Jon") == nil)
        precondition(CorrectionSpan(field: original, selection: NSRange(location: Int.max, length: 1), inserted: "Jon") == nil)
        precondition(CorrectionSpan(field: String(repeating: "a", count: CorrectionSpan.maximumFieldLength + 1),
                                    selection: NSRange(location: 0, length: 0), inserted: "Jon") == nil)
    }
}
