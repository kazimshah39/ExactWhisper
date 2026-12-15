import ApplicationServices
import Carbon.HIToolbox

/// Only installed while dictation can be cancelled, plus the release of a consumed press.
@MainActor
final class DictationEscape {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var consumed = false
    private var releaseWatch: Task<Void, Never>?
    private var allowedModifiers: CGEventFlags = []
    private var cancel: (() -> Void)?

    isolated deinit { uninstall() }

    func update(enabled: Bool, heldKey: ShortcutKey?, cancel: @escaping () -> Void) {
        self.cancel = enabled ? cancel : nil
        allowedModifiers = Self.modifiers(for: heldKey)
        if !enabled {
            if !consumed { uninstall() }
        } else if tap == nil {
            // Use existing Accessibility access. Never request access from a key handler.
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
                AppDiagnostics.log(.shortcut, "escape.unavailable", ["accessibility": String(AXIsProcessTrusted()),
                    "secureInput": String(IsSecureEventInputEnabled())])
                return
            }
            let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                               eventsOfInterest: mask, callback: Self.receive,
                                               userInfo: Unmanaged.passUnretained(self).toOpaque()),
                  let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
                AppDiagnostics.log(.shortcut, "escape.tapCreationFailed")
                return
            }
            self.tap = port
            self.source = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
        }
    }

    private func uninstall() {
        releaseWatch?.cancel()
        releaseWatch = nil
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        consumed = false
    }

    private nonisolated static let receive: CGEventTapCallBack = { _, type, event, context in
        guard Thread.isMainThread, let context else { return Unmanaged.passUnretained(event) }
        let filter = Unmanaged<DictationEscape>.fromOpaque(context).takeUnretainedValue()
        let keyEvent = type == .keyDown || type == .keyUp
        guard !keyEvent || event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape else {
            return Unmanaged.passUnretained(event)
        }
        let flags = keyEvent ? event.flags : []
        let repeated = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let handled = MainActor.assumeIsolated { filter.handle(type, flags: flags, repeated: repeated) }
        return handled ? nil : Unmanaged.passUnretained(event)
    }

    private func handle(_ type: CGEventType, flags: CGEventFlags, repeated: Bool) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            AppDiagnostics.log(.shortcut, "escape.tapDisabled", ["reason": type == .tapDisabledByTimeout ? "timeout" : "userInput"])
            if let tap, (consumed || cancel != nil), AXIsProcessTrusted(), !IsSecureEventInputEnabled() {
                CGEvent.tapEnable(tap: tap, enable: true)
            } else { uninstall() }
            return false
        }
        if type == .keyUp {
            guard consumed else { return false }
            releasePress()
            return true
        }
        guard type == .keyDown else { return false }
        if repeated { return consumed }
        // A new press must not be swallowed even if macOS did not deliver the previous release.
        consumed = false
        guard let cancel, !IsSecureEventInputEnabled(),
              flags.intersection(PhysicalModifier.shortcutFlags).subtracting(allowedModifiers).isEmpty else {
            releasePress()
            return false
        }
        consumed = true
        releaseWatch?.cancel()
        releaseWatch = Task { [weak self] in
            // Recover from a release lost while the tap was disabled (e.g. system UI took focus).
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                if !PhysicalModifier.keyIsDown(UInt32(kVK_Escape)) { releasePress(); return }
            }
        }
        cancel()
        return true
    }

    private func releasePress() {
        consumed = false
        releaseWatch?.cancel()
        releaseWatch = nil
        if cancel == nil { uninstall() }
    }

    private static func modifiers(for key: ShortcutKey?) -> CGEventFlags {
        guard let key else { return [] }
        if let modifier = PhysicalModifier(rawValue: key.keyCode), key.isStandalone { return modifier.flag }
        let mapping: [(UInt32, CGEventFlags)] = [(UInt32(cmdKey), .maskCommand), (UInt32(shiftKey), .maskShift),
                                                (UInt32(optionKey), .maskAlternate), (UInt32(controlKey), .maskControl)]
        return mapping.reduce(into: []) { flags, entry in
            if key.modifiers & entry.0 != 0 { flags.insert(entry.1) }
        }
    }
}
