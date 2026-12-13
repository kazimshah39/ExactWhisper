import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import CryptoKit
import OSLog

/// Only fixed decision codes and OS error numbers belong here, never field contents or identity.
enum CorrectionDiagnostics {
    static let log = Logger(subsystem: "com.kazim.exactwhisper", category: "CorrectionSuggestions")
}

/// A focus snapshot for one insertion. The normal paste path never reads field text.
@MainActor
final class InsertionTarget {
    enum Method: Equatable {
        case selectedText, paste, fallbackPaste, terminalPaste

        var requiresSingleLine: Bool { self == .fallbackPaste || self == .terminalPaste }
    }

    enum Purpose { case automatic, explicit }
    enum Surface { case native, web, unknown }

    /// Stronger than paste targeting: titles and missing metadata cannot identify a background document.
    enum CorrectionDocument: Equatable {
        case native(String)
        case focusedNativeField
        case web(AXUIElement, URL)

        init?(surface: Surface, nativeMarker: String??, webArea: AXUIElement?, webURL: URL?) {
            switch surface {
            case .native:
                guard let marker = nativeMarker else { return nil } // Failed AX query, not a missing attribute.
                if let marker, !marker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // AXDocument is an open document URL as a string, not a title or filename.
                    guard let url = URL(string: marker), Self.hasDocumentLocation(url) else { return nil }
                    self = .native(marker)
                } else {
                    self = .focusedNativeField
                }
            case .web:
                guard let webArea, let webURL, Self.hasDocumentLocation(webURL) else { return nil }
                self = .web(webArea, webURL)
            case .unknown:
                return nil
            }
        }

        func permitsRead(current: Self?, focused: Bool) -> Bool {
            self == current && (self != .focusedNativeField || focused)
        }

        private static func hasDocumentLocation(_ url: URL) -> Bool {
            switch url.scheme?.lowercased() {
            case "http", "https": return url.host?.isEmpty == false
            case "file": return url.path.hasPrefix("/") && url.path != "/"
            default: return false // No reliable location, e.g. about:blank or about:srcdoc.
            }
        }
    }

    private struct Snapshot {
        let application: NSRunningApplication
        let window: AXUIElement?
        let element: AXUIElement?
        let method: Method?
        let role: String?
        let terminal: Bool
        let document: String?
        let title: String?
        let webArea: AXUIElement?
        let webURL: URL?
        let correctionDocument: CorrectionDocument?
    }

    private let snapshot: Snapshot
    private let purpose: Purpose
    private var interaction: Interaction?
    fileprivate var application: NSRunningApplication { snapshot.application }
    fileprivate var method: Method? { snapshot.method }
    fileprivate var element: AXUIElement? { snapshot.element }
    fileprivate var terminal: Bool { snapshot.terminal }
    private var observer: AXObserver?
    private var appActivation: (any NSObjectProtocol)?
    private var valid = true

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
        guard target.beginObservation(), target.stillFocused() else { return nil }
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
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }

        // Missing AX information is different from a failed or timed-out query.
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let reportedWindow = root.optionalElement(kAXFocusedWindowAttribute),
              let reportedFocus = root.optionalElement(kAXFocusedUIElementAttribute) else { return nil }
        let focus = reportedFocus ?? system.optionalElement(kAXFocusedUIElementAttribute).flatMap { $0 }
        guard focus.map({ $0.belongs(to: app) }) ?? true else { return nil }
        var window = reportedWindow
        guard window.map({ $0.belongs(to: app) }) ?? true else { return nil }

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
                  let owner = focus.optionalElement(kAXWindowAttribute) else { return nil }
            if let owner {
                guard owner.belongs(to: app), window.map({ CFEqual(owner, $0) }) ?? true else { return nil }
                window = window ?? owner
            }
            role = focusRole
            subrole = focusSubrole
            enabled = focusEnabled
            // For containers, AXEditable=false can describe a wrapper around an editor.
            if let role, textRoles.contains(role) || role == "AXDocument" {
                guard let editability = focus.optionalAttribute("AXEditable", as: Bool.self) else { return nil }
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
        let webURL = webAddress(of: webArea)
        var method = chooseMethod(role: role, subrole: subrole, enabled: enabled,
                                  editable: role == kAXGroupRole || role == "AXWebArea" ? nil : editable,
                                  exactField: exact, selectedTextWritable: selectedTextWritable, valueWritable: valueWritable,
                                  surface: surface, visible: visible, terminal: terminal)
        var nativeMarker: String??
        var title: String?
        var modal = role == kAXSheetRole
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
            }
            nativeMarker = window.optionalAttribute(kAXDocumentAttribute, as: String.self)
            title = window.attribute(kAXTitleAttribute) as? String
        }
        let document = nativeMarker.flatMap { $0 }
        if method == .fallbackPaste || (purpose == .automatic && method == .terminalPaste) {
            let focusedChild = focus != nil && role != nil && role != kAXWindowRole && role != kAXApplicationRole && role != kAXUnknownRole
            if !allowsFallback(purpose, hasWindow: window != nil, hasFocusedChild: focusedChild,
                               hasFocusedElement: focus != nil,
                               hasWindowMarker: document?.isEmpty == false || title?.isEmpty == false || webURL != nil,
                               modal: modal) { method = nil }
        }
        guard app == NSWorkspace.shared.frontmostApplication, !IsSecureEventInputEnabled() else { return nil }
        let correctionDocument = CorrectionDocument(surface: surface, nativeMarker: nativeMarker, webArea: webArea, webURL: webURL)
        return Snapshot(application: app, window: window, element: focus, method: method, role: role,
                        terminal: terminal, document: document, title: title, webArea: webArea, webURL: webURL,
                        correctionDocument: correctionDocument)
    }

    private static func webAddress(of area: AXUIElement?) -> URL? {
        (area?.attribute(kAXURLAttribute) as? URL).flatMap { $0.scheme != nil ? $0 : nil }
    }

    /// An incomplete ancestry is never enough evidence for a direct write.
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
                guard result == .success || !requireAXObservers else { return false }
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
            if activatedPID != pid { MainActor.assumeIsolated { self?.cancelObservation() } }
        }
        return true
    }

    private nonisolated static let focusChanged: AXObserverCallback = { _, _, notification, context in
        guard let context else { return }
        let target = Unmanaged<InsertionTarget>.fromOpaque(context).takeUnretainedValue()
        let kind = notification as String
        MainActor.assumeIsolated {
            if kind == kAXTitleChangedNotification, target.snapshot.webURL != nil { return }
            target.cancelObservation()
        }
    }

    fileprivate func stillFocused() -> Bool { valid && matchesFocusedField() && stillUnchanged() }

    private func matchesFocusedField() -> Bool {
        guard !application.isTerminated, let current = Self.focusedSnapshot(for: purpose) else { return false }
        return application == current.application && method == current.method && snapshot.role == current.role &&
            terminal == current.terminal && Self.same(snapshot.window, current.window) && Self.same(snapshot.element, current.element) &&
            sameDocument(as: current)
    }

    /// Used only on the opted-in auto-paste path, in a verified native or web text field.
    fileprivate func correctionProbe(for text: String) -> CorrectionProbe? {
        guard purpose == .automatic else { return nil }
        guard !terminal else {
            CorrectionDiagnostics.log.notice("baseline: skipped terminal")
            return nil
        }
        guard let element, let window = snapshot.window, let document = snapshot.correctionDocument else {
            CorrectionDiagnostics.log.notice("baseline: skipped opaque or unverified field")
            return nil
        }
        let native = method == .selectedText || method == .paste
        // A browser's accessibility tree may expose only a web area or a hidden editing
        // proxy. Use the same real field and page for all reads; never walk to another input.
        let readableWebField: Bool
        if method == .fallbackPaste, case .web = document,
           snapshot.role.map(Self.textRoles.contains) == true, element.hasTextArea,
           let editable = element.optionalAttribute("AXEditable", as: Bool.self), editable != false {
            readableWebField = true
        } else {
            readableWebField = false
        }
        guard (native || readableWebField), matchesCorrectionField() else {
            CorrectionDiagnostics.log.notice("baseline: skipped opaque or unverified field")
            return nil
        }
        guard text.utf16.count <= CorrectionSpan.maximumDictationLength else {
            CorrectionDiagnostics.log.notice("baseline: dictation exceeds length limit")
            return nil
        }
        guard let field = Self.correctionValue(element) else { return nil }
        guard let selection = Self.correctionSelection(element), matchesCorrectionField() else {
            CorrectionDiagnostics.log.notice("baseline: selection unreadable or focus changed during read")
            return nil
        }
        guard let span = CorrectionSpan(field: field, selection: selection, inserted: text) else {
            CorrectionDiagnostics.log.notice("baseline: selection range invalid or insertion would exceed field limit")
            return nil
        }
        CorrectionDiagnostics.log.notice("baseline: ready, webField=\(readableWebField)")
        return CorrectionProbe(processID: application.processIdentifier, element: element, span: span,
                               isFocused: matchesCorrectionField, canReadFinalEdit: { [self] in
            if document == .focusedNativeField { return matchesCorrectionField() }
            return correctionElement(element, stillIn: window)
        })
    }

    /// For reading after insertion, do not compare a write method or a mutable window title.
    /// An edit can change either even though the exact field/window/document is the same.
    private func matchesCorrectionField() -> Bool {
        guard let field = snapshot.element, let window = snapshot.window,
              NSWorkspace.shared.frontmostApplication == application,
              correctionElement(field, stillIn: window, focused: true) else { return false }
        // Verify focus last: without a document marker, the read is only safe while this exact field is focused.
        let root = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.05)
        guard let focusedWindow = root.optionalElement(kAXFocusedWindowAttribute).flatMap({ $0 }),
              CFEqual(window, focusedWindow),
              let focusedField = root.optionalElement(kAXFocusedUIElementAttribute).flatMap({ $0 }),
              CFEqual(field, focusedField) else { return false }
        return NSWorkspace.shared.frontmostApplication == application
    }

    private func correctionElement(_ field: AXUIElement, stillIn window: AXUIElement, focused: Bool = false) -> Bool {
        guard let document = snapshot.correctionDocument,
              AXIsProcessTrusted(), !IsSecureEventInputEnabled(), !application.isTerminated,
              field.belongs(to: application),
              field.attribute(kAXRoleAttribute) as? String == snapshot.role,
              let owner = field.optionalElement(kAXWindowAttribute).flatMap({ $0 }), CFEqual(owner, window) else { return false }
        let (surface, area) = Self.fieldSurface(field, role: snapshot.role, in: application)
        let current = CorrectionDocument(surface: surface,
            nativeMarker: surface == .native ? window.optionalAttribute(kAXDocumentAttribute, as: String.self) : nil,
            webArea: area, webURL: Self.webAddress(of: area))
        return document.permitsRead(current: current, focused: focused)
    }

    static func isTerminal(bundleIdentifier: String?, role: String?, subrole: String? = nil) -> Bool {
        role == "AXTerminal" || subrole == "AXTerminal" || bundleIdentifier.map(terminalBundleIDs.contains) == true
    }

    private static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm",
        "org.alacritty", "net.kovidgoyal.kitty", "dev.warp.Warp-Stable", "dev.warp.Warp-Preview"
    ]

    fileprivate static func correctionValue(_ element: AXUIElement) -> String? {
        guard !IsSecureEventInputEnabled(),
              let subrole = element.optionalAttribute(kAXSubroleAttribute, as: String.self),
              subrole != kAXSecureTextFieldSubrole, subrole != "AXTerminal",
              let protected = element.optionalAttribute("AXProtectedContent", as: Bool.self), protected != true else {
            CorrectionDiagnostics.log.notice("field read: terminal or secure content could not be ruled out")
            return nil
        }
        let count = element.attribute(kAXNumberOfCharactersAttribute) as? Int
        if let count, !(0...CorrectionSpan.maximumFieldLength).contains(count) {
            CorrectionDiagnostics.log.notice("field read: field exceeds length limit")
            return nil
        }
        guard let field = element.attribute(kAXValueAttribute) as? String ?? count.flatMap({ element.stringForRange(length: $0) }) else {
            CorrectionDiagnostics.log.notice("field read: no readable Accessibility text value")
            return nil
        }
        guard field.utf16.count <= CorrectionSpan.maximumFieldLength else {
            CorrectionDiagnostics.log.notice("field read: field exceeds length limit")
            return nil
        }
        return field
    }

    fileprivate static func correctionSelection(_ element: AXUIElement) -> NSRange? {
        guard let value = element.attribute(kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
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
        switch AXUIElementCopyAttributeValue(self, name as CFString, &value) {
        case .success: return (value as? T).map { .some($0) }
        case .noValue, .attributeUnsupported, .notImplemented: return .some(nil)
        default: return nil
        }
    }

    func optionalElement(_ name: String) -> AXUIElement?? {
        guard let result = optionalAttribute(name, as: CFTypeRef.self) else { return nil }
        guard let result else { return .some(nil) }
        guard CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return .some((result as! AXUIElement))
    }

    func stringForRange(length: Int) -> String? {
        var range = CFRange(location: 0, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(self, kAXStringForRangeParameterizedAttribute as CFString,
                                                                parameter, &value)
        return status == .success ? value as? String : nil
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

/// Exact placement inferred from the pre-insertion selection, not by searching a document for the transcript.
struct CorrectionSpan {
    static let maximumFieldLength = 8_192
    static let maximumDictationLength = 1_024
    let inserted: String
    private let prefixLength: Int
    private let suffixLength: Int
    // Verify adjacent text stayed untouched without retaining the contents outside the dictation.
    private let prefixHash: SHA256.Digest
    private let suffixHash: SHA256.Digest

    init?(field: String, selection: NSRange, inserted: String) {
        let length = field.utf16.count
        guard !inserted.isEmpty, inserted.utf16.count <= Self.maximumDictationLength,
              length <= Self.maximumFieldLength,
              selection.location >= 0, selection.location <= length,
              selection.length >= 0, selection.length <= length - selection.location,
              length - selection.length + inserted.utf16.count <= Self.maximumFieldLength,
              let range = Self.stringRange(selection, in: field) else { return nil }
        self.inserted = inserted
        prefixLength = selection.location
        suffixLength = length - selection.location - selection.length
        prefixHash = Self.digest(field[..<range.lowerBound])
        suffixHash = Self.digest(field[range.upperBound...])
    }

    func verifiesInsertion(field: String, selection: NSRange) -> Bool {
        selection == NSRange(location: prefixLength + inserted.utf16.count, length: 0) &&
            editedText(in: field).map { $0.utf16.elementsEqual(inserted.utf16) } == true
    }

    func editedText(in field: String) -> String? {
        let length = field.utf16.count
        let end = length - suffixLength
        guard length <= Self.maximumFieldLength, end >= prefixLength,
              end - prefixLength <= Self.maximumDictationLength,
              let range = Self.stringRange(NSRange(location: prefixLength, length: end - prefixLength), in: field),
              Self.digest(field[..<range.lowerBound]) == prefixHash,
              Self.digest(field[range.upperBound...]) == suffixHash else { return nil }
        return String(field[range])
    }

    private static func stringRange(_ range: NSRange, in text: String) -> Range<String.Index>? {
        guard let result = Range(range, in: text), NSRange(result, in: text) == range,
              (result.lowerBound == text.endIndex || text.indices.contains(result.lowerBound)),
              (result.upperBound == text.endIndex || text.indices.contains(result.upperBound)) else { return nil }
        return result
    }

    private static func digest(_ text: Substring) -> SHA256.Digest { SHA256.hash(data: Data(text.utf8)) }
}

@MainActor
struct CorrectionProbe {
    let processID: pid_t
    let element: AXUIElement
    let span: CorrectionSpan
    let isFocused: @MainActor () -> Bool
    let canReadFinalEdit: @MainActor () -> Bool

    fileprivate func confirmsInsertion() -> Bool {
        guard isFocused() else {
            CorrectionDiagnostics.log.notice("verification: original field is no longer focused or identifiable")
            return false
        }
        guard let field = InsertionTarget.correctionValue(element) else { return false }
        guard let selection = InsertionTarget.correctionSelection(element), isFocused() else {
            CorrectionDiagnostics.log.notice("verification: selection unreadable or focus changed during read")
            return false
        }
        let verified = span.verifiesInsertion(field: field, selection: selection)
        CorrectionDiagnostics.log.notice("verification: inserted text and caret match=\(verified)")
        return verified
    }

    func readFinalEdit(readValue: @MainActor (AXUIElement) -> String? = InsertionTarget.correctionValue) -> String? {
        // A span hash checks the edit, not the document. Establish identity before touching field text.
        guard canReadFinalEdit() else {
            CorrectionDiagnostics.log.notice("edit read: original field is no longer identifiable")
            return nil
        }
        guard let field = readValue(element) else { return nil }
        guard canReadFinalEdit() else {
            CorrectionDiagnostics.log.notice("edit read: original field changed during read")
            return nil
        }
        let edited = span.editedText(in: field)
        if edited == nil {
            CorrectionDiagnostics.log.notice("edit read: surrounding text changed or inserted range no longer fits")
        }
        return edited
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
        return !(target.terminal || method.requiresSingleLine) || isSingleLineTerminalText(text)
    }

    /// A posted paste doesn't have an acknowledgement in macOS.
    static func insert(_ text: String, target: InsertionTarget, waitForShortcutRelease: Bool = true,
                       canPostPaste: (CGKeyCode) -> Bool = { _ in true },
                       onVerifiedInsertion: ((CorrectionProbe) -> Void)? = nil) async -> PasteDelivery {
        defer { target.cancelObservation() }
        let diagnostics = onVerifiedInsertion != nil
        guard !text.isEmpty, let method = target.method, allows(text, in: target), !Task.isCancelled else {
            if diagnostics { CorrectionDiagnostics.log.notice("paste: cancelled or text not allowed in target") }
            return .notPosted
        }
        var probe: CorrectionProbe?
        let delivery: PasteDelivery
        switch method {
        case .selectedText:
            guard let element = target.element, target.stillFocused() else {
                if diagnostics { CorrectionDiagnostics.log.notice("paste: original field or interaction changed before insertion") }
                return .notPosted
            }
            if diagnostics {
                probe = target.correctionProbe(for: text)
                guard target.stillFocused(), !Task.isCancelled else {
                    CorrectionDiagnostics.log.notice("paste: focus changed or cancelled during baseline check")
                    return .notPosted
                }
            }
            // Never retry an attempted AX write via paste; an app may have acted
            // on it even when AX reports a failure or times out.
            delivery = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString,
                text as CFString) == .success ? .posted : .notPosted
        case .paste, .terminalPaste, .fallbackPaste:
            let pasteKey = pasteKeyCode()
            guard CGPreflightPostEventAccess(), canPostPaste(pasteKey) else {
                if diagnostics { CorrectionDiagnostics.log.notice("paste: shortcut conflict or event permission unavailable") }
                return .notPosted
            }
            if waitForShortcutRelease, !(await waitForPasteKeys(pasteKey)) {
                if diagnostics { CorrectionDiagnostics.log.notice("paste: keys did not settle or attempt cancelled") }
                return .notPosted
            }
            guard !Task.isCancelled, let events = makePasteEvents(keyCode: pasteKey) else {
                if diagnostics { CorrectionDiagnostics.log.notice("paste: cancelled or could not create Command-V") }
                return .notPosted
            }
            if diagnostics {
                if target.stillFocused() { probe = target.correctionProbe(for: text) }
                else { CorrectionDiagnostics.log.notice("baseline: original field or interaction changed before paste") }
            }
            // Browser editors can read the clipboard on another run loop or process.
            let settle: Duration = target.method == .paste ? .milliseconds(250) : .milliseconds(750)
            let protection = PasteShortcutGuard(key: pasteKey)
            protection.tag(events)
            delivery = await ClipboardPaste.perform(text, on: .general, settle: settle,
                                                    protectWith: protection, verify: target.stillFocused) {
                // No suspension between this last foreground check and posting the one chord.
                guard !waitForShortcutRelease || pasteKeysReleased(pasteKey),
                      pasteKey == pasteKeyCode(), canPostPaste(pasteKey),
                      !IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication == target.application,
                      target.stillUnchanged() else { return false }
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
        guard diagnostics else { return delivery }
        guard delivery.posted else {
            let reason = delivery == .clipboardCannotBePreserved ? "clipboard could not be preserved" : "insertion was not posted"
            CorrectionDiagnostics.log.notice("paste: \(reason, privacy: .public)")
            return delivery
        }
        if let probe {
            // A safe paste was already posted. It can change input counters itself;
            // confirmation instead relies on exact field, document, text and caret.
            if Task.isCancelled {
                CorrectionDiagnostics.log.notice("verification: cancelled before paste could be confirmed")
            } else if probe.confirmsInsertion() {
                onVerifiedInsertion?(probe)
            }
        }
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
