import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox

/// A focus snapshot for one insertion. No field text is read or retained.
@MainActor
final class InsertionTarget {
    enum Method: String {
        case selectedText, paste, fallbackPaste, terminalPaste

        var requiresSingleLine: Bool { self == .fallbackPaste || self == .terminalPaste }
    }

    enum Purpose: String { case automatic, explicit }
    enum Surface { case native, web, unknown }

    private struct Snapshot {
        let application: NSRunningApplication
        let window: AXUIElement?
        let element: AXUIElement?
        let method: Method?
        let role: String?
        let document: String?
        let title: String?
        let webArea: AXUIElement?
        let webURL: URL?
    }

    private let snapshot: Snapshot
    private let purpose: Purpose
    private var interaction: Interaction?
    fileprivate var application: NSRunningApplication { snapshot.application }
    fileprivate var method: Method? { snapshot.method }
    fileprivate var element: AXUIElement? { snapshot.element }
    private var observer: AXObserver?
    private var appActivation: (any NSObjectProtocol)?
    private var valid = true
    private var invalidatedBy: String?

    private init(_ snapshot: Snapshot, purpose: Purpose, interaction: Interaction?) {
        self.snapshot = snapshot
        self.purpose = purpose
        self.interaction = interaction
    }

    isolated deinit { cancelObservation() }

    /// Automatic capture is called once, when recording stops. Explicit paste captures its own destination.
    static func capture(purpose: Purpose) -> InsertionTarget? {
        let interaction = Interaction.current()
        guard let snapshot = focusedSnapshot(for: purpose), let method = snapshot.method else { return nil }
        let target = InsertionTarget(snapshot, purpose: purpose,
                                     interaction: purpose == .automatic || method != .selectedText ? interaction : nil)
        guard target.beginObservation() else {
            AppDiagnostics.log(.paste, "capture.observationUnavailable", ["purpose": purpose.rawValue])
            return nil
        }
        guard target.stillFocused() else { return nil }
        AppDiagnostics.log(.paste, "capture.accepted", ["purpose": purpose.rawValue, "method": method.rawValue,
            "app": snapshot.application.bundleIdentifier ?? "unknown", "role": snapshot.role ?? "none"])
        return target
    }

    /// Invalidates the snapshot immediately and releases its notifications.
    fileprivate func cancelObservation() {
        valid = false
        if let observer {
            CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer))
            self.observer = nil
        }
        if let appActivation {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivation)
            self.appActivation = nil
        }
    }

    struct Interaction: Equatable {
        let keys: UInt32
        let clicks: [UInt32]

        static func current() -> Self {
            let buttons: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            return .init(keys: CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown),
                         clicks: buttons.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) })
        }
    }

    /// An explicit click on our nonactivating Retry button is not a move to another field.
    func allowIndicatorClick(_ click: Interaction) {
        guard purpose == .automatic, valid, let original = interaction,
              click.keys == original.keys,
              click.clicks == [original.clicks[0] &+ 1, original.clicks[1], original.clicks[2]],
              click == .current(), matchesFocusedField() else { return }
        interaction = click
    }

    // Custom editors and browsers can expose only a container (or no AX field).
    // Reject known controls rather than requiring all apps to expose a text role.
    private static let nonTextRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole,
        kAXMenuItemRole, kAXMenuRole, kAXMenuBarRole, kAXMenuBarItemRole, kAXStaticTextRole,
        kAXImageRole, "AXLink", kAXDisclosureTriangleRole, kAXScrollBarRole, kAXSliderRole,
        kAXIncrementorRole, kAXTabGroupRole, kAXToolbarRole, kAXSplitterRole, "AXDockItem"
    ]
    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    static func chooseMethod(role: String?, subrole: String? = nil, enabled: Bool? = nil, editable: Bool? = nil,
                             exactField: Bool = false, selectedTextWritable: Bool = false, valueWritable: Bool = false,
                             surface: Surface = .unknown, visible: Bool = false, terminal: Bool = false) -> Method? {
        guard enabled != false, subrole != kAXSecureTextFieldSubrole, role != kAXSecureTextFieldSubrole,
              role.map({ !nonTextRoles.contains($0) }) ?? true else { return nil }
        if terminal { return exactField ? .terminalPaste : .fallbackPaste }
        guard editable != false else { return nil }
        // Browsers can report that AXSelectedText is writable without applying the edit.
        // A hidden native text proxy can do the same. Use the app's paste action instead.
        if exactField, visible, let role, textRoles.contains(role) {
            if surface == .native, selectedTextWritable { return .selectedText }
            if surface == .native, valueWritable || editable == true { return .paste }
        }
        return .fallbackPaste
    }

    static func allowsFallback(_ purpose: Purpose, hasWindow: Bool, hasFocusedChild: Bool,
                               hasFocusedElement: Bool, hasWindowMarker: Bool, modal: Bool) -> Bool {
        guard !modal else { return false }
        switch purpose {
        case .automatic: return hasWindow && (hasFocusedChild || hasWindowMarker)
        case .explicit: return hasWindow || hasFocusedElement
        }
    }

    private static func focusedSnapshot(for purpose: Purpose) -> Snapshot? {
        func reject(_ reason: String, app: NSRunningApplication? = nil, _ details: [String: String] = [:]) -> Snapshot? {
            AppDiagnostics.log(.paste, "target.rejected", details.merging(["purpose": purpose.rawValue, "reason": reason,
                "app": app?.bundleIdentifier ?? "unknown"]) { _, new in new })
            return nil
        }
        guard AXIsProcessTrusted() else { return reject("accessibilityNotGranted") }
        guard !IsSecureEventInputEnabled() else { return reject("secureInput") }
        guard let app = NSWorkspace.shared.frontmostApplication else { return reject("noForegroundApp") }
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return reject("ownWindowFocused") }

        // Missing AX information is different from a failed or timed-out query.
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let reportedWindow = root.optionalElement(kAXFocusedWindowAttribute) else { return reject("focusedWindowQueryFailed", app: app) }
        guard let reportedFocus = root.optionalElement(kAXFocusedUIElementAttribute) else { return reject("focusedElementQueryFailed", app: app) }
        let focus = reportedFocus ?? system.optionalElement(kAXFocusedUIElementAttribute).flatMap { $0 }
        guard focus.map({ $0.belongs(to: app) }) ?? true else { return reject("focusedElementBelongsToDifferentApp") }
        var window = reportedWindow
        guard window.map({ $0.belongs(to: app) }) ?? true else { return reject("focusedWindowBelongsToDifferentApp") }

        var role: String?
        var subrole: String?
        var enabled: Bool?
        var editable: Bool?
        var exact = false
        if let focus {
            AXUIElementSetMessagingTimeout(focus, 0.05)
            guard let focusRole = focus.optionalAttribute(kAXRoleAttribute, as: String.self),
                  let focusSubrole = focus.optionalAttribute(kAXSubroleAttribute, as: String.self),
                  let focusEnabled = focus.optionalAttribute(kAXEnabledAttribute, as: Bool.self),
                  let owner = focus.optionalElement(kAXWindowAttribute) else { return reject("focusedControlQueryFailed", app: app) }
            if let owner {
                guard owner.belongs(to: app), window.map({ CFEqual(owner, $0) }) ?? true else { return reject("controlWindowMismatch") }
                window = window ?? owner
            }
            role = focusRole
            subrole = focusSubrole
            enabled = focusEnabled
            // For containers, AXEditable=false can describe a wrapper around an editor.
            if let role, textRoles.contains(role) || role == "AXDocument" {
                guard let editability = focus.optionalAttribute("AXEditable", as: Bool.self) else { return reject("editabilityQueryFailed") }
                editable = editability
            }
            exact = owner != nil && reportedWindow != nil && focus.attribute(kAXFocusedAttribute) as? Bool == true
        }
        // A terminal can expose a writable text area or only an opaque container.
        let terminal = isTerminal(bundleIdentifier: app.bundleIdentifier, role: role, subrole: subrole)
        var surface = Surface.unknown
        var visible = false
        var selectedTextWritable = false
        var valueWritable = false
        var webArea: AXUIElement?
        if let focus, !terminal, purpose == .automatic || (exact && role.map({ textRoles.contains($0) }) == true) {
            (surface, webArea) = fieldSurface(focus, role: role, in: app)
        }
        if let focus, exact, !terminal, enabled != false, editable != false, subrole != kAXSecureTextFieldSubrole,
           role.map({ textRoles.contains($0) }) == true {
            visible = surface == .native && focus.hasTextArea
            if surface == .native, visible {
                selectedTextWritable = focus.isSettable(kAXSelectedTextAttribute)
                valueWritable = !selectedTextWritable && editable != true && focus.isSettable(kAXValueAttribute)
            }
        }
        // Paste targeting compares only the active web area's address, not its text or
        // selection. Without a valid address, use the stricter title check.
        let webURL = (webArea?.attribute(kAXURLAttribute) as? URL).flatMap { $0.scheme != nil ? $0 : nil }
        let method = chooseMethod(role: role, subrole: subrole, enabled: enabled,
                                  editable: role == kAXGroupRole || role == "AXWebArea" ? nil : editable,
                                  exactField: exact, selectedTextWritable: selectedTextWritable, valueWritable: valueWritable,
                                  surface: surface, visible: visible, terminal: terminal)
        guard method != nil else {
            return reject(subrole == kAXSecureTextFieldSubrole || role == kAXSecureTextFieldSubrole ? "secureField" : "disabledOrNonEditableControl",
                          app: app, ["role": role ?? "none"])
        }
        var document: String?
        var title: String?
        var modal = role == kAXSheetRole
        var modalQueryFailed = false
        if let window, purpose == .automatic || method == .fallbackPaste {
            if let windowSubrole = window.optionalAttribute(kAXSubroleAttribute, as: String.self),
               let isModal = window.optionalAttribute(kAXModalAttribute, as: Bool.self),
               let sheets = window.optionalAttribute("AXSheets", as: [AXUIElement].self) {
                modal = modal || windowSubrole == kAXDialogSubrole || windowSubrole == kAXSystemDialogSubrole ||
                    isModal == true || sheets?.isEmpty == false
            } else {
                // Failed reads cannot authorize an opaque or terminal paste. Do not
                // block a verified native field for that reason alone.
                modal = true
                modalQueryFailed = true
            }
            document = window.attribute(kAXDocumentAttribute) as? String
            title = window.attribute(kAXTitleAttribute) as? String
        }
        if method == .fallbackPaste || (purpose == .automatic && method == .terminalPaste) {
            let focusedChild = focus != nil && role != nil && role != kAXWindowRole && role != kAXApplicationRole && role != kAXUnknownRole
            if !allowsFallback(purpose, hasWindow: window != nil, hasFocusedChild: focusedChild,
                               hasFocusedElement: focus != nil,
                               hasWindowMarker: document?.isEmpty == false || title?.isEmpty == false || webURL != nil,
                               modal: modal) {
                return reject(modalQueryFailed ? "windowQueryFailed" : modal ? "modalWindow" : "missingFallbackTarget",
                              app: app, ["window": String(window != nil), "focus": String(focus != nil), "role": role ?? "none"])
            }
        }
        guard app == NSWorkspace.shared.frontmostApplication else { return reject("foregroundAppChanged") }
        guard !IsSecureEventInputEnabled() else { return reject("secureInput") }
        return Snapshot(application: app, window: window, element: focus, method: method, role: role,
                        document: document, title: title, webArea: webArea, webURL: webURL)
    }

    /// An incomplete ancestry is never enough evidence for a direct write.
    static func isTerminal(bundleIdentifier: String?, role: String?, subrole: String? = nil) -> Bool {
        role == "AXTerminal" || subrole == "AXTerminal" || bundleIdentifier.map(terminalBundleIDs.contains) == true
    }

    private static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm",
        "org.alacritty", "net.kovidgoyal.kitty", "dev.warp.Warp-Stable", "dev.warp.Warp-Preview"
    ]

    private static func fieldSurface(_ field: AXUIElement, role: String?, in app: NSRunningApplication) -> (Surface, AXUIElement?) {
        if role == "AXWebArea" { return (.web, field) }
        let deadline = ContinuousClock.now + .milliseconds(100)
        var visited: Set<AXUIElement> = [field]
        var child = field
        for _ in 0..<16 {
            guard ContinuousClock.now < deadline,
                  let parent = child.optionalElement(kAXParentAttribute).flatMap({ $0 }),
                  parent.belongs(to: app), visited.insert(parent).inserted else { return (.unknown, nil) }
            AXUIElementSetMessagingTimeout(parent, 0.05)
            switch parent.attribute(kAXRoleAttribute) as? String {
            case "AXWebArea": return (.web, parent)
            case kAXWindowRole, kAXApplicationRole: return (.native, nil)
            case nil: return (.unknown, nil)
            default: child = parent
            }
        }
        return (.unknown, nil)
    }

    private func beginObservation() -> Bool {
        let pid = application.processIdentifier
        let requireAXObservers = purpose == .automatic && (method == .selectedText || method == .paste)
        var value: AXObserver?
        if AXObserverCreate(pid, Self.focusChanged, &value) == .success, let value {
            let root = AXUIElementCreateApplication(pid)
            let context = Unmanaged.passUnretained(self).toOpaque()
            for event in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
                let result = AXObserverAddNotification(value, root, event as CFString, context)
                guard result == .success || !requireAXObservers else {
                    AppDiagnostics.log(.paste, "observer.subscriptionFailed", ["notification": event, "status": String(result.rawValue)])
                    return false
                }
            }
            if (purpose == .automatic || method == .fallbackPaste), let window = snapshot.window {
                _ = AXObserverAddNotification(value, window, kAXTitleChangedNotification as CFString, context)
            }
            observer = value
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(value), .commonModes)
        } else if requireAXObservers {
            return false
        }
        appActivation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            if activatedPID != pid {
                MainActor.assumeIsolated { self?.invalidateFocus(reason: "appActivated") }
            }
        }
        return true
    }

    private nonisolated static let focusChanged: AXObserverCallback = { _, _, notification, context in
        guard let context else { return }
        let target = Unmanaged<InsertionTarget>.fromOpaque(context).takeUnretainedValue()
        let kind = notification as String
        MainActor.assumeIsolated {
            if kind == kAXTitleChangedNotification, target.snapshot.webURL != nil { return }
            target.invalidateFocus(reason: kind)
        }
    }

    private func invalidateFocus(reason: String) {
        guard valid else { return }
        invalidatedBy = reason
        cancelObservation()
    }

    fileprivate func stillFocused() -> Bool {
        guard valid else {
            AppDiagnostics.log(.paste, "target.invalidated", ["purpose": purpose.rawValue, "reason": invalidatedBy ?? "observationEnded"])
            return false
        }
        guard matchesFocusedField() else { return false }
        guard stillUnchanged() else {
            AppDiagnostics.log(.paste, "target.interveningInput", ["purpose": purpose.rawValue])
            return false
        }
        return true
    }

    private func matchesFocusedField() -> Bool {
        guard !application.isTerminated else {
            AppDiagnostics.log(.paste, "target.appExited", ["purpose": purpose.rawValue])
            return false
        }
        guard let current = Self.focusedSnapshot(for: purpose) else { return false }
        let match = application == current.application && method == current.method && snapshot.role == current.role &&
            Self.same(snapshot.window, current.window) && Self.same(snapshot.element, current.element) && sameDocument(as: current)
        if !match {
            AppDiagnostics.log(.paste, "target.changed", ["purpose": purpose.rawValue,
                "app": String(application != current.application), "method": String(method != current.method),
                "role": String(snapshot.role != current.role), "window": String(!Self.same(snapshot.window, current.window)),
                "control": String(!Self.same(snapshot.element, current.element)), "document": String(!sameDocument(as: current))])
        }
        return match
    }

    fileprivate func stillUnchanged() -> Bool {
        // A caret move or a terminal pane switch may leave Accessibility focus unchanged.
        // Compare only input counts, not contents. Tool-driven pane switches can be invisible.
        valid && (interaction.map { $0 == .current() } ?? true)
    }

    private func sameDocument(as current: Snapshot) -> Bool {
        guard snapshot.document == current.document else { return false }
        if let url = snapshot.webURL {
            // A page can change its title without moving focus (for example, unread counts).
            // Keep the web area and URL pinned rather than treating the title as identity.
            return url == current.webURL && Self.same(snapshot.webArea, current.webArea)
        }
        return snapshot.title == current.title && Self.same(snapshot.webArea, current.webArea)
    }

    private static func same(_ original: AXUIElement?, _ current: AXUIElement?) -> Bool {
        switch (original, current) {
        case let (a?, b?): CFEqual(a, b)
        case (nil, nil): true
        default: false
        }
    }
}

@MainActor
private extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value
    }

    // Outer nil means the query failed, not that the attribute is absent.
    func optionalAttribute<T>(_ name: String, as _: T.Type) -> T?? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(self, name as CFString, &value)
        switch status {
        case .success: return (value as? T).map { .some($0) }
        case .noValue, .attributeUnsupported, .notImplemented: return .some(nil)
        default:
            AppDiagnostics.log(.paste, "ax.queryFailed", ["attribute": name, "status": String(status.rawValue)])
            return nil
        }
    }

    func optionalElement(_ name: String) -> AXUIElement?? {
        guard let result = optionalAttribute(name, as: CFTypeRef.self) else { return nil }
        guard let result else { return .some(nil) }
        guard CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return .some((result as! AXUIElement))
    }

    func belongs(to app: NSRunningApplication) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(self, &pid) == .success && pid == app.processIdentifier
    }

    var hasTextArea: Bool {
        guard let value = attribute(kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) && size.width > 0 && size.height > 0
    }

    func isSettable(_ name: String) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(self, name as CFString, &writable) == .success && writable.boolValue
    }
}

@MainActor
enum TextInsertion {
    static var accessibilityAuthorized: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func allows(_ text: String, in target: InsertionTarget) -> Bool {
        guard let method = target.method else { return false }
        return !method.requiresSingleLine || isSingleLineTerminalText(text)
    }

    /// A posted paste doesn't have an acknowledgement in macOS.
    static func insert(_ text: String, target: InsertionTarget, waitForShortcutRelease: Bool = true,
                       canPostPaste: (CGKeyCode) -> Bool = { _ in true }) async -> PasteDelivery {
        defer { target.cancelObservation() }
        guard !text.isEmpty, let method = target.method, allows(text, in: target), !Task.isCancelled else {
            AppDiagnostics.log(.paste, "delivery.rejected", ["reason": Task.isCancelled ? "cancelled" : text.isEmpty ? "empty" : "textNotAllowed"])
            return .notPosted
        }
        let delivery: PasteDelivery
        switch method {
        case .selectedText:
            guard let element = target.element, target.stillFocused() else { return .notPosted }
            // Never retry an attempted AX write via paste; an app may have acted
            // on it even when AX reports a failure or times out.
            let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            AppDiagnostics.log(.paste, "ax.write", ["status": String(status.rawValue)])
            delivery = status == .success ? .posted : .notPosted
        case .paste, .terminalPaste, .fallbackPaste:
            let pasteKey = pasteKeyCode()
            guard CGPreflightPostEventAccess() else {
                AppDiagnostics.log(.paste, "post.permissionMissing")
                return .notPosted
            }
            guard canPostPaste(pasteKey) else {
                AppDiagnostics.log(.paste, "post.shortcutConflict")
                return .notPosted
            }
            if waitForShortcutRelease, !(await waitForPasteKeys(pasteKey)) {
                AppDiagnostics.log(.paste, "post.keysDidNotSettle", ["cancelled": String(Task.isCancelled)])
                return .notPosted
            }
            guard !Task.isCancelled, let events = makePasteEvents(keyCode: pasteKey) else {
                AppDiagnostics.log(.paste, "post.noSyntheticEvent", ["cancelled": String(Task.isCancelled)])
                return .notPosted
            }
            // Browser editors can read the clipboard on another run loop or process.
            let settle: Duration = target.method == .paste ? .milliseconds(250) : .milliseconds(750)
            let protection = PasteShortcutGuard(key: pasteKey)
            protection.tag(events)
            delivery = await ClipboardPaste.perform(text, on: .general, settle: settle,
                                                    protectWith: protection, verify: target.stillFocused) {
                // No suspension between this last foreground check and posting the one chord.
                let blocked: String?
                if waitForShortcutRelease && !pasteKeysReleased(pasteKey) { blocked = "keysDown" }
                else if pasteKey != pasteKeyCode() { blocked = "keyboardLayoutChanged" }
                else if !canPostPaste(pasteKey) { blocked = "shortcutConflict" }
                else if IsSecureEventInputEnabled() { blocked = "secureInput" }
                else if NSWorkspace.shared.frontmostApplication != target.application { blocked = "foregroundAppChanged" }
                else if !target.stillUnchanged() { blocked = "interveningInput" }
                else { blocked = nil }
                if let blocked {
                    AppDiagnostics.log(.paste, "post.rejected", ["reason": blocked])
                    return false
                }
                // The session can treat the synthetic V as part of the still-held hotkey.
                // For Paste Last, deliver the separate Command–V to the checked app instead.
                // Do not release or change the user’s physical keys.
                for event in events {
                    if waitForShortcutRelease { event.post(tap: .cgSessionEventTap) }
                    else { event.postToPid(target.application.processIdentifier) }
                }
                return true
            }
        }
        AppDiagnostics.log(.paste, "delivery.finished", ["method": method.rawValue, "result": delivery.rawValue])
        return delivery
    }

    static func makePasteEvents(keyCode: CGKeyCode) -> [CGEvent]? {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return nil }
        // Match a normal left Command chord without changing physical modifier state.
        for event in [down, up] { event.flags = [.maskCommand, CGEventFlags(rawValue: 0x0008)] }
        return [down, up]
    }

    nonisolated static func isStandardPasteChord(keyCode: UInt32, modifiers: UInt32, pasteKey: CGKeyCode) -> Bool {
        modifiers == UInt32(cmdKey) && keyCode == UInt32(pasteKey)
    }

    nonisolated static func pasteKeyCode() -> CGKeyCode {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData),
              let bytes = CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()) else {
            return CGKeyCode(kVK_ANSI_V)
        }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboard = UInt32(LMGetKbdType())
        // Dvorak-QWERTY Command and similar layouts translate with Command held.
        for key in UInt16(0)...127 {
            var deadKey: UInt32 = 0
            var count = 0
            var output = [UniChar](repeating: 0, count: 4)
            if UCKeyTranslate(layout, key, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), keyboard,
                              UInt32(kUCKeyTranslateNoDeadKeysMask), &deadKey, output.count, &count, &output) == noErr,
               count == 1, output[0] == 118 { return key } // U+0076, "v"
        }
        return CGKeyCode(kVK_ANSI_V)
    }

    private static func pasteKeysReleased(_ pasteKey: CGKeyCode) -> Bool {
        let flags: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        return CGEventSource.flagsState(.hidSystemState).intersection(flags).isEmpty &&
            !CGEventSource.keyState(.hidSystemState, key: pasteKey)
    }

    private static func waitForPasteKeys(_ pasteKey: CGKeyCode) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while !pasteKeysReleased(pasteKey) {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return false }
        }
        return !Task.isCancelled
    }

    /// An opaque target might be a terminal where newlines or controls can submit input.
    static func isSingleLineTerminalText(_ text: String) -> Bool {
        !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    static func explicitCopy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
