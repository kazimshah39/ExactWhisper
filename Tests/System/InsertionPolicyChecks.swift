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
        correctionSpan()
        print("Insertion policy passed: target safety, clipboard paste events, and exact correction spans.")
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
