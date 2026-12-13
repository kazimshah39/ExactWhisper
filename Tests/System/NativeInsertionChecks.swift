import AppKit
import ApplicationServices
import Carbon.HIToolbox

// Opt-in desktop test: compile with ExactWhisper/System/{ClipboardPaste,InsertionTarget}.swift.
// Runs against separate app instances and private test data, without posting Return.
@main
@MainActor
struct NativeInsertionChecks {
    static func main() async {
        guard ProcessInfo.processInfo.environment["EXACTWHISPER_DESKTOP_QA"] == "1" else {
            print("Desktop QA is off. See docs/macos-testing.md.")
            exit(2)
        }
        do { try await run() } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func run() async throws {
        guard CommandLine.arguments.contains("--desktop"), TextInsertion.accessibilityAuthorized,
              CGPreflightPostEventAccess() else {
            throw CheckError("Desktop QA requires --desktop, Accessibility, and keystroke access.")
        }
        let original = NSWorkspace.shared.frontmostApplication
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer {
            _ = original?.activate()
            try? FileManager.default.removeItem(at: directory)
        }
        _ = NSApplication.shared
        if CommandLine.arguments.contains("--zed") {
            try await checkZed(directory: directory)
        } else if CommandLine.arguments.contains("--browser") {
            try await checkBrowser(directory: directory)
        } else {
            try await checkTextEdit(directory: directory)
            try await checkGhostty(directory: directory)
        }
    }

    static func checkBrowser(directory: URL) async throws {
        let file = directory.appendingPathComponent("paste-check.html")
        let opaque = CommandLine.arguments.contains("--opaque-browser")
        // Count actual browser paste events and assert the resulting editor text. Merely
        // seeing a new AX value (or a successful event post) is not sufficient.
        try Data("""
        <!doctype html><meta charset="utf-8"><title>ExactWhisper QA loading</title>
        <style>#editor { min-height: 65vh; border: 1px solid gray; }</style>
        <div id="editor" aria-label="Paste check" role="textbox" aria-multiline="true"
             contenteditable="true">before after</div>
        <input id="other" aria-label="Other field">
        <script>
          const editor = document.getElementById('editor');
          window.addEventListener('load', () => document.title = 'ExactWhisper QA ready', {once: true});
          editor.addEventListener('click', () => {
            if (editor.textContent === 'before after') getSelection().collapse(editor.firstChild, 7);
            if (\(opaque)) document.title = 'ExactWhisper QA clicked';
          });
          let pastes = 0, enter = 0;
          // Change the title asynchronously, without key input after target capture.
          document.addEventListener('keydown', e => {
            if (e.key === 'F8') {
              e.preventDefault();
              document.title = 'ExactWhisper QA pending title change';
              setTimeout(() => document.title = 'ExactWhisper QA updated title', 1000);
            }
            if (e.key === 'F9') {
              e.preventDefault();
              history.replaceState(null, '', '#different-document-address');
              document.title = 'ExactWhisper QA changed address';
            }
          });
          editor.addEventListener('paste', () => pastes++);
          document.addEventListener('keydown', e => { if (e.key === 'Enter') enter++; });
          editor.addEventListener('input', () => {
            document.title = `ExactWhisper QA ${pastes}/${enter}: ${editor.textContent}`;
          });
        </script>
        """.utf8).write(to: file)
        let chrome = try await open("/Applications/Google Chrome.app", arguments: [
            "--user-data-dir=\(directory.appendingPathComponent("chrome-profile").path)",
            "--no-first-run", "--no-default-browser-check", "--disable-background-mode"
        ] + (opaque ? [] : ["--force-renderer-accessibility"]) + [file.absoluteString])
        defer { _ = chrome.forceTerminate() }
        guard await waitForWindowTitle("ExactWhisper QA ready", in: chrome) else { throw CheckError("Chrome fixture did not load") }
        // The browser can expose its window/title before the renderer can receive clicks.
        try await Task.sleep(for: .milliseconds(500))
        if opaque {
            try clickWindowCenter(in: chrome)
            guard await waitForWindowTitle("ExactWhisper QA clicked", in: chrome) else { throw CheckError("The editor did not receive the click") }
        }
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString("clipboard ", forType: .string) else { throw CheckError("Couldn’t seed the QA clipboard") }
        defer { board.clearContents() }
        if !opaque {
            try clickWindowCenter(in: chrome)
            guard await waitForText("before after", in: chrome) else {
                throw CheckError("Browser did not focus the editor: \(focusStatus(chrome))")
            }
        }
        if !opaque {
            press(kVK_F8, to: chrome, flags: [])
            guard await waitForWindowTitle("ExactWhisper QA pending title change", in: chrome) else {
                throw CheckError("Browser fixture did not schedule the title change")
            }
        }
        guard let target = InsertionTarget.capture(purpose: .automatic) else {
            throw CheckError("Browser editor could not be pinned at stop: \(focusStatus(chrome))")
        }
        if !opaque {
            guard await waitForWindowTitle("ExactWhisper QA updated title", in: chrome) else {
                throw CheckError("Browser fixture did not change its page title")
            }
        }
        // Press normal Command–V after Chrome accepts the dictation but before the
        // temporary clipboard transaction has restored the user's original contents.
        let quickPaste = Task {
            guard await waitForWindowTitle("ExactWhisper QA 1/0: before auto after", in: chrome),
                  board.string(forType: .string) == "auto " else { return false }
            guard let events = TextInsertion.makePasteEvents(keyCode: TextInsertion.pasteKeyCode()) else { return false }
            for event in events { event.post(tap: .cgSessionEventTap) }
            return true
        }
        guard await TextInsertion.insert("auto ", target: target).posted else {
            quickPaste.cancel()
            throw CheckError("Automatic browser paste did not post: \(focusStatus(chrome))")
        }
        guard await quickPaste.value else { throw CheckError("Normal Command–V missed the staged clipboard window") }
        guard await waitForWindowTitle("ExactWhisper QA 2/0: before auto clipboard after", in: chrome) else {
            throw CheckError("Immediate Command–V did not paste the original clipboard exactly once: \(focusStatus(chrome))")
        }
        guard let current = await waitForTarget(in: chrome, purpose: .explicit),
              await TextInsertion.insert("repeat ", target: current).posted else {
            throw CheckError("Explicit browser paste did not post: \(focusStatus(chrome))")
        }
        guard await waitForWindowTitle("ExactWhisper QA 3/0: before auto clipboard repeat after", in: chrome) else {
            throw CheckError("Explicit paste posted but did not produce one browser paste at the caret")
        }
        guard board.string(forType: .string) == "clipboard " else {
            throw CheckError("Browser paste did not restore the clipboard")
        }
        if opaque {
            print("Chrome without forced Accessibility: automatic and explicit paste, immediate Command–V, no Enter, and clipboard restoration passed.")
            return
        }
        guard let stopped = InsertionTarget.capture(purpose: .automatic) else {
            throw CheckError("Could not capture the first field at stop")
        }
        press(kVK_Tab, to: chrome, flags: [])
        guard await waitForField("Other field", in: chrome),
              !(await TextInsertion.insert("Must not move", target: stopped).posted) else {
            throw CheckError("A field change after stop did not block paste")
        }
        guard let nextStop = InsertionTarget.capture(purpose: .automatic),
              await TextInsertion.insert("second field", target: nextStop).posted,
              await waitForText("second field", in: chrome) else {
            throw CheckError("A fresh capture did not paste into the second field")
        }
        press(kVK_Tab, to: chrome, flags: .maskShift)
        guard await waitForText("before auto clipboard repeat after", in: chrome),
              let oldAddress = InsertionTarget.capture(purpose: .automatic) else {
            throw CheckError("Could not pin the editor before changing its address")
        }
        press(kVK_F9, to: chrome, flags: [])
        guard await waitForWindowTitle("ExactWhisper QA changed address", in: chrome),
              !(await TextInsertion.insert("Must not paste", target: oldAddress).posted),
              let stale = InsertionTarget.capture(purpose: .automatic) else {
            throw CheckError("Browser must reject a changed address and allow a fresh target before switching tabs")
        }
        press(kVK_ANSI_T, to: chrome)
        guard await waitForWindowTitle("New Tab", in: chrome),
              !(await TextInsertion.insert("Must not paste", target: stale).posted) else {
            throw CheckError("Browser did not reject a stale tab")
        }
        print("Chrome: stop-time field selection, immediate Command–V, repeat paste, stale field/address/tab rejection, no Enter, and clipboard restoration passed.")
    }

    static func clickWindowCenter(in app: NSRunningApplication) throws {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var window: CFTypeRef?
        guard NSWorkspace.shared.frontmostApplication == app,
              AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { throw CheckError("Fixture window not frontmost") }
        let element = window as! AXUIElement
        var position: CFTypeRef?
        var dimensions: CFTypeRef?
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &dimensions) == .success,
              let position, let dimensions, CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { throw CheckError("Fixture window bounds missing") }
        point.x += size.width / 2
        point.y += size.height / 2
        let source = CGEventSource(stateID: .privateState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
                throw CheckError("Could not create mouse event")
            }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
    }

    static func waitForField(_ title: String, in app: NSRunningApplication) async -> Bool {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        for _ in 0..<35 {
            var focus: CFTypeRef?
            if AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focus) == .success,
               let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(focus as! AXUIElement, kAXTitleAttribute as CFString, &value) == .success,
                   value as? String == title { return true }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    static func waitForWindowTitle(_ text: String, in app: NSRunningApplication) async -> Bool {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        for _ in 0..<35 {
            var window: CFTypeRef?
            if NSWorkspace.shared.frontmostApplication == app,
               AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &window) == .success,
               let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
                var title: CFTypeRef?
                if AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success,
                   (title as? String)?.hasPrefix(text) == true { return true }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    static func checkZed(directory: URL) async throws {
        let file = directory.appendingPathComponent("paste-check.txt")
        try Data().write(to: file)
        // Avoid Zed's single-instance forwarding and keep its test data separate.
        let editor = try await open("/Applications/Zed.app", arguments: ["--user-data-dir", directory.appendingPathComponent("data").path, file.path],
                                    environment: ["ZED_STATELESS": "1"])
        defer { _ = editor.forceTerminate() }
        guard let target = await waitForTarget(in: editor, purpose: .automatic) else { throw CheckError("Could not capture Zed editor") }
        let marker = "ExactWhisper-Zed-QA"
        let previousClipboard = NSPasteboard.general.string(forType: .string)
        guard await TextInsertion.insert(marker, target: target).posted,
              NSPasteboard.general.string(forType: .string) == previousClipboard,
              await saveCheck(marker, in: file, editor: editor) else { throw CheckError("Zed did not receive or save auto-paste text") }
        guard let current = await waitForTarget(in: editor, purpose: .explicit), await TextInsertion.insert(marker, target: current).posted,
              await saveCheck(marker + marker, in: file, editor: editor) else { throw CheckError("Zed did not receive the repeat paste") }
        guard let stale = await waitForTarget(in: editor) else { throw CheckError("Could not capture original Zed tab") }
        press(kVK_ANSI_N, to: editor)
        try await Task.sleep(for: .milliseconds(450))
        guard !(await TextInsertion.insert("Must not paste", target: stale).posted) else { throw CheckError("Zed accepted a stale tab") }
        print("Zed: auto and repeat paste, clipboard restoration, and stale tab rejection passed.")
    }

    static func saveCheck(_ expected: String, in file: URL, editor: NSRunningApplication) async -> Bool {
        press(kVK_ANSI_S, to: editor)
        for _ in 0..<30 {
            if let text = try? String(contentsOf: file, encoding: .utf8), text.trimmingCharacters(in: .newlines) == expected { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    static func checkTextEdit(directory: URL) async throws {
        let url = directory.appendingPathComponent("ExactWhisper System QA.txt")
        try Data("".utf8).write(to: url)
        let editor = try await open("/System/Applications/TextEdit.app", documents: [url])
        defer { _ = editor.forceTerminate() }
        guard let target = await waitForTarget(in: editor) else { throw CheckError("TextEdit target unavailable: \(focusStatus(editor))") }
        let count = NSPasteboard.general.changeCount
        let marker = "ExactWhisper TextEdit QA Türkçe"
        guard await TextInsertion.insert(marker, target: target).posted, await waitForText(marker, in: editor),
              NSPasteboard.general.changeCount == count else {
            throw CheckError("TextEdit did not insert directly without changing the clipboard")
        }
        guard let stale = await waitForTarget(in: editor) else { throw CheckError("Original TextEdit window unavailable") }
        press(kVK_ANSI_N, to: editor)
        try? await Task.sleep(for: .milliseconds(500))
        guard let _ = await waitForTarget(in: editor), !currentText(in: editor).contains(marker) else {
            throw CheckError("TextEdit test window did not change")
        }
        press(kVK_ANSI_W, to: editor)
        guard await waitForText(marker, in: editor),
              !(await TextInsertion.insert("Wrong window", target: stale).posted),
              NSPasteboard.general.changeCount == count else {
            throw CheckError("Target accepted after leaving and returning to the same TextEdit window")
        }
        print("TextEdit: direct insertion and away-and-back focus rejection passed.")
    }

    static func checkGhostty(directory: URL) async throws {
        let test = directory.appendingPathComponent("terminal-qa")
        try Data("#!/bin/sh\nprintf 'ExactWhisper-ready\\n'\nIFS= read -r reply\nprintf 'Unexpected submit: %s\\n' \"$reply\"\n/bin/sleep 60\n".utf8).write(to: test)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: test.path)
        let terminal = try await open("/Applications/Ghostty.app", arguments: [
            "--config-default-files=false", "--window-save-state=never", "--working-directory=\(directory.path)",
            "--title=ExactWhisper System QA", "-e", test.path
        ])
        defer { _ = terminal.forceTerminate() }
        guard await waitForText("ExactWhisper-ready", in: terminal), let target = await waitForTarget(in: terminal) else {
            throw CheckError("Ghostty test pane did not open")
        }
        let count = NSPasteboard.general.changeCount
        guard !(await TextInsertion.insert("No\nsubmit", target: target).posted), NSPasteboard.general.changeCount == count else {
            throw CheckError("Ghostty accepted text that could submit terminal input")
        }
        let marker = "ExactWhisper-Ghostty-QA"
        guard let fresh = await waitForTarget(in: terminal),
              await TextInsertion.insert(marker, target: fresh).posted, await waitForText(marker, in: terminal),
              !currentText(in: terminal).contains("Unexpected submit:"),
              NSPasteboard.general.string(forType: .string) != marker else {
            throw CheckError("Ghostty did not paste the marker without submitting")
        }
        guard let stale = await waitForTarget(in: terminal) else { throw CheckError("Original Ghostty pane unavailable") }
        press(kVK_ANSI_D, to: terminal)
        try? await Task.sleep(for: .milliseconds(600))
        guard let _ = await waitForTarget(in: terminal), !currentText(in: terminal).contains(marker) else {
            throw CheckError("Ghostty test pane did not change")
        }
        press(kVK_ANSI_LeftBracket, to: terminal)
        guard await waitForText(marker, in: terminal),
              !(await TextInsertion.insert("Wrong pane", target: stale).posted) else {
            throw CheckError("Target accepted after leaving and returning to the same Ghostty pane")
        }
        print("Ghostty: guarded paste, no submission, multiline and away-and-back pane rejection passed.")
    }

    static func open(_ path: String, documents: [URL] = [], arguments: [String] = [],
                     environment: [String: String] = [:]) async throws -> NSRunningApplication {
        let url = URL(filePath: path)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true
        config.arguments = arguments
        config.environment = environment
        let oldPIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        let app: NSRunningApplication
        if documents.isEmpty {
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        } else {
            app = try await NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: config)
        }
        guard !oldPIDs.contains(app.processIdentifier) else { throw CheckError("Refusing to use or close an existing app instance") }
        return app
    }

    static func waitForTarget(in app: NSRunningApplication, purpose: InsertionTarget.Purpose = .automatic) async -> InsertionTarget? {
        for _ in 0..<35 {
            if NSWorkspace.shared.frontmostApplication == app, let target = InsertionTarget.capture(purpose: purpose) { return target }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    static func waitForText(_ text: String, in app: NSRunningApplication) async -> Bool {
        for _ in 0..<35 {
            if currentText(in: app).contains(text) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    static func focusStatus(_ app: NSRunningApplication) -> String {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var focus: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focus)
        var status = "front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none") focus=\(result.rawValue)"
        if let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() {
            let element = focus as! AXUIElement
            for key in [kAXRoleAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSubroleAttribute] {
                var value: CFTypeRef?
                let code = AXUIElementCopyAttributeValue(element, key as CFString, &value)
                status += " \(key)=\(value.map { String(describing: $0) } ?? "nil")/\(code.rawValue)"
            }
        }
        return status
    }

    static func currentText(in app: NSRunningApplication) -> String {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var focus: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focus) == .success,
              let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() else { return "" }
        var value: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(focus as! AXUIElement, kAXValueAttribute as CFString, &value)
        return value as? String ?? ""
    }

    static func press(_ key: Int, to app: NSRunningApplication, flags: CGEventFlags = .maskCommand) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: down)
            event?.flags = down ? flags : []
            event?.postToPid(app.processIdentifier)
        }
    }

    struct CheckError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
