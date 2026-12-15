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
            precondition(terminal)
            precondition(Target.chooseMethod(role: kAXTextAreaRole, editable: true, exactField: true,
                                             selectedTextWritable: true, surface: .native, visible: true,
                                             terminal: terminal) == .terminalPaste)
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
        print("Insertion policy passed: target safety and clipboard paste events.")
    }
}
