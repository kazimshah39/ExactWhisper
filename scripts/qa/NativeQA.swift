import AppKit
import ApplicationServices
import CoreServices
import Foundation

// Small AX/keyboard driver for isolated desktop QA. Secrets never go through the clipboard.
@MainActor
func run() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else { throw Failure("Missing command") }
    // The installer only reads the daily window list/tree. Everything else runs in an explicit QA session.
    guard ["policy", "windows", "dump", "trusted"].contains(cmd) ||
            ProcessInfo.processInfo.environment["EXACTWHISPER_DESKTOP_QA"] == "1" else {
        throw Failure("Desktop QA is off. See docs/macos-testing.md.")
    }
    let releasePID = ProcessInfo.processInfo.environment["EXACTWHISPER_RELEASE_QA_PID"]
    if cmd.hasPrefix("release") || releasePID != nil { try requireReleaseGuest() }
    if cmd == "releaseQuarantine" {
        guard args.count == 3, let source = URL(string: args[2]), source.scheme == "https",
              source.host == "github.com", source.user == nil, source.password == nil else {
            throw Failure("Usage: releaseQuarantine FILE PUBLIC_GITHUB_URL")
        }
        var file = URL(fileURLWithPath: args[1])
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "curl",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload,
            kLSQuarantineOriginURLKey as String: source,
            kLSQuarantineDataURLKey as String: source,
        ]
        try file.setResourceValues(values)
        return
    }
    if cmd == "releaseProcess" {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: releaseBundle)
        guard apps.count <= 1 else { throw Failure("Multiple release app processes") }
        if let app = apps.first {
            guard let path = executablePath(app.processIdentifier) else { throw Failure("Release executable path unavailable") }
            print("\(app.processIdentifier)\n\(path)")
        }
        return
    }
    if cmd == "trusted" { print(AXIsProcessTrusted()); return }
    if cmd == "front" { print(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "(none)"); return }
    if cmd == "clip" {
        let values = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.sorted { $0.rawValue < $1.rawValue }.map { [$0.rawValue, item.data(forType: $0)?.base64EncodedString() ?? ""] }
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: values), as: UTF8.self))
        return
    }
    if cmd == "clipRestore" {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let items = try JSONDecoder().decode([[[String]]].self, from: data).map { values in
            let item = NSPasteboardItem()
            for value in values where value.count == 2 {
                if let bytes = Data(base64Encoded: value[1]) {
                    item.setData(bytes, forType: NSPasteboard.PasteboardType(value[0]))
                }
            }
            return item
        }
        NSPasteboard.general.clearContents()
        if !items.isEmpty, !NSPasteboard.general.writeObjects(items) { throw Failure("Clipboard could not be restored") }
        return
    }
    guard args.count >= 2 else { throw Failure("Missing target or action") }
    if ["down", "up", "repeatKey"].contains(cmd) {
        guard let key = UInt16(args[1]) else { throw Failure("Invalid key") }
        let flags = CGEventFlags(rawValue: args.count >= 3 ? UInt64(args[2]) ?? 0 : 0)
        post(key, down: cmd != "up", flags: flags, repeated: cmd == "repeatKey")
        // Keep the HID source alive until WindowServer dispatches this event.
        usleep(180_000)
        return
    }
    if cmd == "frame" || cmd == "screen" {
        if cmd == "screen" {
            guard let display = NSScreen.screens.first else { throw Failure("No display") }
            let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? display
            let frame = screen.visibleFrame
            print("\(frame.minX) \(display.frame.maxY - frame.maxY) \(frame.width) \(frame.height)")
            return
        }
    }
    if cmd == "doubleKey" {
        guard args.count == 3, let key = UInt16(args[1]), let flags = UInt64(args[2]) else {
            throw Failure("Usage: doubleKey KEY FLAGS")
        }
        let modifiers = CGEventFlags(rawValue: flags)
        let source = CGEventSource(stateID: .hidSystemState)
        for _ in 0..<2 {
            for isDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown)
                event?.flags = modifiers
                event?.post(tap: .cghidEventTap)
                usleep(50_000)
            }
        }
        return
    }
    if cmd == "key" {
        guard let key = UInt16(args[1]) else { throw Failure("Invalid key") }
        let flags = CGEventFlags(rawValue: args.count >= 3 ? UInt64(args[2]) ?? 0 : 0)
        let milliseconds = args.count >= 4 ? UInt64(args[3]) ?? 120 : 120
        post(key, down: true, flags: flags)
        if args.count >= 5 {
            usleep(450_000)
            let player = Process()
            player.executableURL = URL(filePath: "/usr/bin/afplay")
            player.arguments = [args[4]]
            try? player.run()
            player.waitUntilExit()
        }
        usleep(useconds_t(milliseconds * 1_000))
        post(key, down: false, flags: flags)
        usleep(80_000)
        return
    }
    if cmd == "type" {
        let value = Array(args[1].utf16)
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { throw Failure("Can’t type") }
        keyDown.keyboardSetUnicodeString(stringLength: value.count, unicodeString: value)
        keyDown.post(tap: .cghidEventTap)
        usleep(75_000)
        keyUp.post(tap: .cghidEventTap)
        usleep(75_000)
        return
    }
    if cmd == "modifier" {
        guard args.count >= 3, let code = UInt16(args[1]), let flags = UInt64(args[2]) else {
            throw Failure("Usage: modifier KEY FLAGS [hold milliseconds]")
        }
        func change(_ flags: UInt64) {
            let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: flags != 0)
            event?.type = .flagsChanged
            event?.flags = CGEventFlags(rawValue: flags)
            event?.post(tap: .cghidEventTap)
        }
        change(flags)
        if args.count == 4, let milliseconds = UInt32(args[3]) {
            usleep(milliseconds * 1_000)
            change(0)
        }
        usleep(80_000)
        return
    }
    if cmd == "keyAction" {
        guard args.count >= 6, let key = UInt16(args[1]), let rawFlags = UInt64(args[2]) else { throw Failure("Use keyAction KEY FLAGS COMMAND BUNDLE LABEL") }
        let flags = CGEventFlags(rawValue: rawFlags)
        post(key, down: true, flags: flags)
        defer { post(key, down: false, flags: flags) }
        usleep(550_000)
        let action = Process()
        action.executableURL = URL(filePath: CommandLine.arguments[0])
        action.arguments = Array(args.dropFirst(3))
        try action.run()
        action.waitUntilExit()
        guard action.terminationStatus == 0 else { throw Failure("Key action failed") }
        usleep(250_000)
        return
    }
    if cmd == "clipSet" {
        let item = NSPasteboardItem()
        item.setString(args[1], forType: .string)
        item.setString("{\\rtf1\\ansi QA document}", forType: .rtf)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects([item]) else { throw Failure("Clipboard could not be written") }
        return
    }
    let bundle = args[1]
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { throw Failure("Not running: \(bundle)") }
    if cmd.hasPrefix("release") || releasePID != nil {
        guard bundle == releaseBundle, let releasePID, Int32(releasePID) == app.processIdentifier,
              let path = executablePath(app.processIdentifier),
              path == ProcessInfo.processInfo.environment["EXACTWHISPER_RELEASE_QA_EXECUTABLE"] else {
            throw Failure("Not the harness-verified release process")
        }
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    switch cmd {
    case "releaseQuit":
        guard app.terminate() else { throw Failure("Release app could not be asked to quit") }
    case "releaseKey":
        guard args.count == 4, let key = UInt16(args[2]), [5, 36].contains(key),
              let flags = UInt64(args[3]), flags == (key == 5 ? 1179648 : 0),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            throw Failure("Only a frontmost release app can receive the file-picker keys")
        }
        let modifiers = CGEventFlags(rawValue: flags)
        post(key, down: true, flags: modifiers)
        usleep(100_000)
        post(key, down: false, flags: modifiers)
        usleep(80_000)
    case "releaseSetKey":
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let field = element(root, kAXFocusedUIElementAttribute),
              string(field, kAXIdentifierAttribute) == "deepgram.key",
              string(field, kAXSubroleAttribute) == kAXSecureTextFieldSubrole else {
            throw Failure("The release app’s Deepgram secure field must be focused")
        }
        // The caller bounds the input; read until EOF to handle a short pipe read.
        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        guard (1...4096).contains(bytes.count), bytes.allSatisfy({ (33...126).contains($0) }),
              let key = String(data: bytes, encoding: .ascii) else { throw Failure("Invalid key input") }
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, key as CFString) == .success else {
            throw Failure("Could not set the secure field")
        }
    case "policy": print("\(app.processIdentifier) \(app.activationPolicy.rawValue)")
    case "activate":
        guard app.activate() else { throw Failure("Could not activate \(bundle)") }
    case "windows":
        for w in elements(root, kAXWindowsAttribute) { print(string(w, kAXTitleAttribute) ?? "(untitled)") }
    case "frame", "size":
        guard args.count > 2, let w = elements(root, kAXWindowsAttribute).first(where: { string($0, kAXTitleAttribute)?.contains(args[2]) == true }) else {
            throw Failure("Window not found")
        }
        if cmd == "size" {
            guard args.count == 5, let width = Double(args[3]), let height = Double(args[4]) else { throw Failure("Expected width and height") }
            var size = CGSize(width: width, height: height)
            guard let axSize = AXValueCreate(.cgSize, &size) else { throw Failure("Could not encode size") }
            let status = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, axSize)
            guard status == .success else { throw Failure("Resize returned \(status.rawValue)") }
        } else {
            let (origin, size) = try geometry(w)
            print("\(origin.x) \(origin.y) \(size.width) \(size.height)")
        }
    case "close":
        guard let w = elements(root, kAXWindowsAttribute).first(where: { string($0, kAXTitleAttribute)?.contains(args.count > 2 ? args[2] : "Settings") == true }),
              let button = element(w, kAXCloseButtonAttribute) else { throw Failure("No close button") }
        try press(button)
    case "dump": dumpTree(root, depth: 0, maxDepth: args.count >= 3 ? Int(args[2]) ?? 12 : 12,
                          redactSecure: releasePID != nil)
    case "value":
        guard let focused = element(root, kAXFocusedUIElementAttribute), let value = string(focused, kAXValueAttribute) else { throw Failure("Focused field has no text value") }
        print(value)
    case "focused":
        guard let focused = element(root, kAXFocusedUIElementAttribute) else { throw Failure("No focused field") }
        for key in [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                    kAXFocusedAttribute, kAXEnabledAttribute, kAXWindowAttribute, kAXHelpAttribute] {
            if let v = value(focused, key) { print("\(key): \(v)") }
            else { print("\(key): n/a") }
        }
        if let window = element(root, kAXFocusedWindowAttribute), let owner = element(focused, kAXWindowAttribute) {
            print("Same window: \(CFEqual(window, owner))")
        }
        for key in [kAXSelectedTextAttribute, kAXValueAttribute] {
            var writable = DarwinBoolean(false)
            print("\(key) writable: \(AXUIElementIsAttributeSettable(focused, key as CFString, &writable).rawValue) \(writable)")
        }
    case "enabled":
        guard args.count >= 3, let match = find(root, name: args[2]), let enabled = value(match, kAXEnabledAttribute) as? Bool else {
            throw Failure("No enabled state for control \(args.dropFirst(2))")
        }
        print(enabled)
    case "state":
        guard args.count >= 3, let match = find(root, name: args[2]), let value = value(match, kAXValueAttribute) else {
            throw Failure("No value for control \(args.dropFirst(2))")
        }
        print(value)
    case "choose":
        guard args.count == 4, let picker = find(root, name: args[2], actionable: true) else {
            throw Failure("Usage: choose BUNDLE PICKER OPTION")
        }
        try press(picker)
        for attempt in 0..<40 {
            let picker = find(root, name: args[2], actionable: true) ?? picker
            let children = elements(picker, kAXChildrenAttribute)
            if attempt == 12 && children.isEmpty { try press(picker) }
            if let option = children.lazy.compactMap({ find($0, name: args[3], actionable: true) }).first {
                try press(option)
                return
            }
            usleep(30_000)
        }
        dumpTree(picker, depth: 0, maxDepth: 5)
        throw Failure("Option not found in picker \(args[2]): \(args[3])")
    case "perform", "click", "set":
        guard args.count >= 3, let match = find(root, name: args[2], actionable: cmd == "perform") else {
            throw Failure("Control not found: \(args.dropFirst(2))")
        }
        if cmd == "perform" { try press(match) }
        else if cmd == "click" {
            let point = try center(match)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(80_000)
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(120_000)
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(100_000)
        } else {
            guard args.count >= 4 else { throw Failure("Missing new value") }
            let status = AXUIElementSetAttributeValue(match, kAXValueAttribute as CFString, args[3] as CFString)
            guard status == .success else { throw Failure("Set value returned \(status.rawValue)") }
        }
    case "focus":
        guard args.count >= 3, let match = find(root, name: args[2]) else { throw Failure("Field not found: \(args.dropFirst(2))") }
        let value = AXUIElementSetAttributeValue(match, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard value == .success else { throw Failure("Focus returned \(value.rawValue)") }
    default: throw Failure("Unknown command \(cmd)")
    }
}

@MainActor func post(_ key: CGKeyCode, down: Bool, flags: CGEventFlags, repeated: Bool = false) {
    let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: key, keyDown: down)
    event?.flags = flags
    if repeated { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
    event?.post(tap: .cghidEventTap)
}

private let releaseBundle = "com.kazim.exactwhisper"

private func executablePath(_ pid: pid_t) -> String? {
    var buffer = [UInt8](repeating: 0, count: 4096) // PROC_PIDPATHINFO_MAXSIZE
    let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    return count > 0 ? String(bytes: buffer.prefix { $0 != 0 }, encoding: .utf8) : nil
}

private func requireReleaseGuest() throws {
    var vm: Int32 = 0
    var size = MemoryLayout.size(ofValue: vm)
    let virtualized = sysctlbyname("kern.hv_vmm_present", &vm, &size, nil, 0) == 0 && vm == 1
    let uid = getuid()
    var console = stat()
    guard ProcessInfo.processInfo.environment["EXACTWHISPER_PUBLIC_DMG_QA"] == "1",
          virtualized, uid != 0, stat("/dev/console", &console) == 0, console.st_uid == uid,
          NSUserName() == "atartqa" else {
        throw Failure("Release QA requires the logged-in atartqa macOS guest")
    }
}

struct Failure: LocalizedError { let message: String; init(_ message: String) { self.message = message }; var errorDescription: String? { message } }

func value(_ item: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success ? value : nil
}
func elements(_ item: AXUIElement, _ name: String) -> [AXUIElement] { value(item, name) as? [AXUIElement] ?? [] }
func element(_ item: AXUIElement, _ name: String) -> AXUIElement? {
    guard let item = value(item, name), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(item, to: AXUIElement.self)
}
func string(_ item: AXUIElement, _ name: String) -> String? { value(item, name) as? String }
func description(_ item: AXUIElement) -> [String] {
    [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXValueAttribute].compactMap { string(item, $0) }
}
func dumpTree(_ item: AXUIElement, depth: Int, maxDepth: Int, redactSecure: Bool = false) {
    let fields = redactSecure && string(item, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        ? [kAXRoleAttribute, kAXIdentifierAttribute].compactMap { string(item, $0) }
        : description(item)
    print(String(repeating: "  ", count: depth) + fields.joined(separator: " | "))
    if depth < maxDepth {
        for child in elements(item, kAXChildrenAttribute) {
            dumpTree(child, depth: depth + 1, maxDepth: maxDepth, redactSecure: redactSecure)
        }
    }
}
func find(_ item: AXUIElement, name: String, depth: Int = 0, actionable: Bool = false) -> AXUIElement? {
    let fields = description(item)
    let labels = fields.dropFirst()
    let role = fields.first ?? ""
    if !actionable || ["AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXLink"].contains(role) {
        if labels.contains(name) || (actionable && labels.contains(where: {
            $0.hasPrefix(name + ", ") || $0.hasPrefix(name + "\n") || $0.hasPrefix(name + " · ")
        })) { return item }
    }
    if depth < 32 {
        for child in elements(item, kAXChildrenAttribute) {
            if let match = find(child, name: name, depth: depth + 1, actionable: actionable) { return match }
        }
    }
    return nil
}
func press(_ item: AXUIElement) throws {
    let status = AXUIElementPerformAction(item, kAXPressAction as CFString)
    guard status == .success else { throw Failure("Press returned \(status.rawValue)") }
}

func center(_ item: AXUIElement) throws -> CGPoint {
    let (origin, dimensions) = try geometry(item)
    return CGPoint(x: origin.x + dimensions.width / 2, y: origin.y + dimensions.height / 2)
}

func geometry(_ item: AXUIElement) throws -> (CGPoint, CGSize) {
    guard let position = value(item, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
          let size = value(item, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { throw Failure("Item is offscreen") }
    var origin = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
          AXValueGetValue(unsafeDowncast(size, to: AXValue.self), .cgSize, &dimensions), dimensions.height > 0 else {
        throw Failure("Item has no frame")
    }
    return (origin, dimensions)
}

do { try MainActor.assumeIsolated { try run() } }
catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
