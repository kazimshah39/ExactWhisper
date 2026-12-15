import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Carbon handles normal keys and chords. Only standalone modifiers need a read-only event tap.
@MainActor
final class HotkeyRegistry {
    private struct Combination: Hashable {
        let keyCode: UInt32
        let modifiers: UInt32
        init(keyCode: UInt32, modifiers: UInt32) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
        init(_ binding: HotkeyBinding) {
            self.init(keyCode: binding.keyCode, modifiers: binding.modifiers)
        }
    }

    private struct Registration {
        let binding: HotkeyBinding
        let reference: EventHotKeyRef
    }

    private static let signature: OSType = 0x53796C6C // 'Syll'
    private nonisolated static let modifierMask = UInt32(cmdKey | shiftKey | optionKey | controlKey)
    private static let systemKeyProblem = "This shortcut is assigned in macOS Keyboard Shortcuts."
    private static let unavailableTapProblem = "Couldn’t listen for modifier shortcuts. Try reopening ExactWhisper."
    private var registrations: [UInt32: Registration] = [:]
    private var handlerRef: EventHandlerRef?
    private static var nextID: UInt32 = 0
    private var carbonDown: Set<UInt32> = []
    private var standalone: [UInt32: HotkeyBinding] = [:]
    private var holdIDs: Set<UUID> = []
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var modifierPress: ModifierPress?
    private var modifierGeneration: UInt64 = 0
    private var holdTask: Task<Void, Never>?
    private var releaseWatch: Task<Void, Never>?
    private var monitoringWatch: Task<Void, Never>?
    private var lastHealth: MonitoringHealth?
    private var suspectedLostModifier: UInt64?
    private var suspectedLostCarbon: Set<UInt32> = []
    private var handler: (@MainActor (UUID, Bool) -> Void)?
    private var onInterruptedHold: (@MainActor (UUID) -> Void)?

    isolated deinit {
        holdTask?.cancel()
        releaseWatch?.cancel()
        monitoringWatch?.cancel()
        removeTap()
        if let handlerRef { RemoveEventHandler(handlerRef) }
        for registration in registrations.values { UnregisterEventHotKey(registration.reference) }
    }

    nonisolated static var hasStandaloneMonitoringPermission: Bool { CGPreflightListenEventAccess() }

    nonisolated static func requiresMonitoring(_ key: ShortcutKey) -> Bool {
        key.isStandalone && PhysicalModifier(rawValue: key.keyCode) != nil
    }

    var standaloneMonitoringActive: Bool { tapIsEnabled && Self.hasStandaloneMonitoringPermission }

    private var tapIsEnabled: Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    nonisolated static func keyProblem(keyCode: UInt32, modifiers: UInt32) -> String? {
        if keyCode == UInt32(kVK_Escape), modifiers == 0 { return "Escape is reserved for cancelling shortcut setup." }
        if keyCode == UInt32(kVK_CapsLock) { return "Caps Lock is reserved for changing typing mode." }
        if modifiers == UInt32(cmdKey),
           TextInsertion.isStandardPasteChord(keyCode: keyCode, modifiers: modifiers, pasteKey: TextInsertion.pasteKeyCode()) {
            return "Command–V is reserved for normal paste. Choose a different shortcut."
        }
        if keyCode > 127 || modifiers & ~modifierMask != 0 ||
            (modifiers != 0 && PhysicalModifier(rawValue: keyCode) != nil) {
            return "Choose one key, or a key with Command, Control, Option, or Shift."
        }
        return nil
    }

    /// Keeps unchanged registrations live. Rejects all rows in an ambiguous combination
    /// rather than starting a different dictation route based on their list order.
    @discardableResult
    func replace(_ bindings: [HotkeyBinding], holdIDs: Set<UUID> = [],
        onInterruptedHold: (@MainActor (UUID) -> Void)? = nil,
        handler: @escaping @MainActor (UUID, Bool) -> Void) -> [UUID: String] {
        let ids = Dictionary(grouping: bindings, by: \.id)
        let combinations = Dictionary(grouping: bindings, by: Combination.init)
        let systemKeys = bindings.isEmpty ? [] : Self.systemKeys()
        var carbon: [HotkeyBinding] = []
        var modifierBindings: [UInt32: HotkeyBinding] = [:]
        var conflicts: [UUID: String] = [:]
        for binding in bindings {
            if ids[binding.id, default: []].count > 1 {
                conflicts[binding.id] = "This shortcut is listed more than once."
            } else if let problem = Self.keyProblem(keyCode: binding.keyCode, modifiers: binding.modifiers) {
                conflicts[binding.id] = problem
            } else if combinations[Combination(binding), default: []].count > 1 {
                conflicts[binding.id] = "This key combination is used by another ExactWhisper shortcut."
            } else if systemKeys.contains(Combination(binding)) {
                conflicts[binding.id] = Self.systemKeyProblem
            } else if PhysicalModifier(rawValue: binding.keyCode) != nil {
                modifierBindings[binding.keyCode] = binding
            } else {
                carbon.append(binding)
            }
        }

        if let press = modifierPress, modifierBindings[press.binding.keyCode] != press.binding ||
            holdIDs.contains(press.binding.id) != self.holdIDs.contains(press.binding.id) {
            interruptModifier()
        }
        self.handler = handler
        self.holdIDs = holdIDs
        self.onInterruptedHold = onInterruptedHold
        standalone = modifierBindings
        defer { refreshMonitoringWatch() }
        if standalone.isEmpty {
            removeTap()
        } else if !Self.hasStandaloneMonitoringPermission {
            interruptModifier()
            removeTap()
            for binding in standalone.values { conflicts[binding.id] = "Allow Input Monitoring to use modifier-only shortcuts." }
        } else {
            if !tapIsEnabled {
                interruptModifier()
                removeTap()
                installTap()
            }
            if !tapIsEnabled {
                for binding in standalone.values { conflicts[binding.id] = Self.unavailableTapProblem }
            }
        }

        let wanted = Set(carbon)
        for (id, registration) in registrations where !wanted.contains(registration.binding) {
            UnregisterEventHotKey(registration.reference)
            registrations[id] = nil
            carbonDown.remove(id)
            suspectedLostCarbon.remove(id)
        }
        defer {
            AppDiagnostics.log(.shortcut, "registration.updated", ["carbon": String(registrations.count),
                "modifier": String(standalone.count), "tapActive": String(tapIsEnabled), "conflicts": String(conflicts.count),
                "monitoringGranted": standalone.isEmpty ? "notNeeded" : String(Self.hasStandaloneMonitoringPermission),
                "secureInput": String(IsSecureEventInputEnabled())])
            for (id, reason) in conflicts { AppDiagnostics.log(.shortcut, "registration.rejected", ["binding": id.uuidString, "reason": reason]) }
        }
        guard !carbon.isEmpty else { return conflicts }

        if handlerRef == nil {
            let status = installHandler()
            guard status == noErr else {
                for binding in carbon { conflicts[binding.id] = "Couldn’t listen for global shortcuts (macOS error \(status))." }
                return conflicts
            }
        }

        let installed = Set(registrations.values.map(\.binding))
        for binding in carbon where !installed.contains(binding) {
            Self.nextID &+= 1
            let nextID = Self.nextID
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(binding.keyCode, binding.modifiers,
                EventHotKeyID(signature: Self.signature, id: nextID), GetEventDispatcherTarget(),
                UInt32(kEventHotKeyExclusive), &reference)
            if status == noErr, let reference {
                registrations[nextID] = Registration(binding: binding, reference: reference)
            } else if status == eventHotKeyExistsErr {
                conflicts[binding.id] = "This shortcut is already in use or reserved by macOS."
            } else {
                conflicts[binding.id] = "Couldn’t register this shortcut (macOS error \(status))."
            }
        }
        return conflicts
    }

    /// A keyboard layout change can make a registered chord become the paste key.
    func canPostPaste(_ pasteKey: CGKeyCode) -> Bool {
        !registrations.values.contains {
            TextInsertion.isStandardPasteChord(keyCode: $0.binding.keyCode, modifiers: $0.binding.modifiers, pasteKey: pasteKey)
        }
    }

    static func reservedKeyProblem(keyCode: UInt32, modifiers: UInt32) -> String? {
        systemKeys().contains(Combination(keyCode: keyCode, modifiers: modifiers)) ? systemKeyProblem : nil
    }

    // Carbon may accept a registration even when a symbolic system shortcut takes precedence.
    private static func systemKeys() -> Set<Combination> {
        var result: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&result) == noErr,
            let rows = result?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return Set(rows.compactMap { row in
            guard let enabled = row[kHISymbolicHotKeyEnabled as String] as? NSNumber, enabled.boolValue,
                let code = row[kHISymbolicHotKeyCode as String] as? NSNumber,
                let modifiers = row[kHISymbolicHotKeyModifiers as String] as? NSNumber,
                modifiers.uint32Value & ~modifierMask == 0 else { return nil }
            return Combination(keyCode: code.uint32Value, modifiers: modifiers.uint32Value)
        })
    }

    private func installHandler() -> OSStatus {
        let events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyReleased))
        ]
        return InstallEventHandler(GetEventDispatcherTarget(), Self.receive, events.count, events,
            Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
    }

    private nonisolated static let receive: EventHandlerUPP = { _, event, context in
        guard Thread.isMainThread, let event, let context else { return OSStatus(eventNotHandledErr) }
        var id = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr else { return OSStatus(eventNotHandledErr) }
        let rawID = id.id
        let signature = id.signature
        let isDown = GetEventKind(event) == OSType(kEventHotKeyPressed)
        let registry = Unmanaged<HotkeyRegistry>.fromOpaque(context).takeUnretainedValue()
        // The event dispatcher delivers these on the AppKit main event loop. Capture
        // the target before returning to the loop, not in a newly scheduled Task.
        return MainActor.assumeIsolated {
            guard signature == HotkeyRegistry.signature, let binding = registry.registrations[rawID]?.binding else {
                return OSStatus(eventNotHandledErr)
            }
            registry.receiveCarbon(rawID, binding: binding, isDown: isDown)
            return noErr
        }
    }

    private func receiveCarbon(_ id: UInt32, binding: HotkeyBinding, isDown: Bool) {
        if isDown {
            // An exclusive Carbon chord may not be visible to all event taps.
            interruptModifier()
            guard carbonDown.insert(id).inserted else { return }
            suspectedLostCarbon.remove(id)
            ensureReleaseWatch()
        } else {
            guard carbonDown.contains(id) else { return }
            suspectedLostCarbon.remove(id)
            // Carbon may release on a modifier key-up; only re-arm once the trigger key is up.
            guard !PhysicalModifier.keyIsDown(binding.keyCode) else { return }
            carbonDown.remove(id)
        }
        handler?(binding.id, isDown)
    }

    private struct ModifierPress {
        let binding: HotkeyBinding
        let modifier: PhysicalModifier
        var started = false
    }

    private func installTap() {
        let mask = [CGEventType.flagsChanged, .keyDown, .keyUp].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: Self.receiveTap, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return }
        tap = port
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private struct MonitoringHealth: Equatable {
        let enabled: Bool
        let secureInput: Bool
    }

    private func refreshMonitoringWatch() {
        guard !standalone.isEmpty else {
            monitoringWatch?.cancel()
            monitoringWatch = nil
            lastHealth = nil
            return
        }
        reportMonitoringHealth()
        guard monitoringWatch == nil else { return }
        // No events may arrive when macOS silences the tap. Sample flags, not keystrokes.
        monitoringWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2), tolerance: .seconds(1)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                reportMonitoringHealth()
            }
        }
    }

    private func reportMonitoringHealth() {
        guard AppDiagnostics.shared.isEnabled else { lastHealth = nil; return }
        let health = MonitoringHealth(enabled: tapIsEnabled, secureInput: IsSecureEventInputEnabled())
        guard lastHealth != health else { return }
        lastHealth = health
        AppDiagnostics.log(.shortcut, "monitoring.changed", ["tapActive": String(health.enabled),
            "secureInput": String(health.secureInput)])
    }

    private func removeTap() {
        if let tap { CFMachPortInvalidate(tap) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
    }

    private nonisolated static let receiveTap: CGEventTapCallBack = { _, type, event, context in
        if Thread.isMainThread, let context {
            let registry = Unmanaged<HotkeyRegistry>.fromOpaque(context).takeUnretainedValue()
            // Discard unneeded data. Ordinary key events only invalidate a pending modifier;
            // never read their virtual key codes or characters.
            let flags = type == .flagsChanged ? event.flags : []
            let keyCode = UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            MainActor.assumeIsolated { registry.receiveModifierEvent(type, keyCode: keyCode, flags: flags) }
        }
        return Unmanaged.passUnretained(event)
    }

    private func receiveModifierEvent(_ type: CGEventType, keyCode: UInt32, flags: CGEventFlags) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            interruptModifier()
            if let tap, Self.hasStandaloneMonitoringPermission { CGEvent.tapEnable(tap: tap, enable: true) }
            AppDiagnostics.log(.shortcut, "tap.disabled", ["reason": type == .tapDisabledByTimeout ? "timeout" : "userInput",
                "restored": String(tapIsEnabled), "secureInput": String(IsSecureEventInputEnabled())])
        case .keyDown, .keyUp:
            // Escape has its own optional filter. A passed-through Escape must not cancel an active hold.
            if keyCode != UInt32(kVK_Escape) || modifierPress?.started != true { interruptModifier() }
        case .flagsChanged:
            if let press = modifierPress {
                if press.binding.keyCode == keyCode, !press.modifier.isDown(in: flags) {
                    modifierGeneration &+= 1
                    modifierPress = nil
                    holdTask?.cancel()
                    holdTask = nil
                    // Check the release too: same-family opposite-side presses
                    // can leave the generic modifier flag true.
                    if !PhysicalModifier.shortcutFlags.intersection(flags).isEmpty {
                        if press.started { reportInterruptedHold(press.binding.id) }
                    } else if press.started {
                        handler?(press.binding.id, false)
                    } else if !holdIDs.contains(press.binding.id) {
                        handler?(press.binding.id, true)
                        handler?(press.binding.id, false)
                    }
                    return
                }
                if press.binding.keyCode != keyCode { interruptModifier() }
                return
            }
            guard let binding = standalone[keyCode], let modifier = PhysicalModifier(rawValue: keyCode),
                modifier.isIsolated(in: flags), carbonDown.isEmpty else { return }
            modifierGeneration &+= 1
            modifierPress = ModifierPress(binding: binding, modifier: modifier)
            ensureReleaseWatch()
            if holdIDs.contains(binding.id) { beginDeliberateHold() }
        default:
            break
        }
    }

    private func beginDeliberateHold() {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(400))
        let generation = modifierGeneration
        holdTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, let press = modifierPress, let tap,
                CGEvent.tapIsEnabled(tap: tap), press.modifier.isCurrentlyIsolated else { return }
            commitDeliberateHold(generation: generation)
        }
    }

    private func commitDeliberateHold(generation: UInt64) {
        guard modifierGeneration == generation, let press = modifierPress, !press.started else { return }
        modifierPress?.started = true
        handler?(press.binding.id, true)
    }

    private func interruptModifier() {
        guard let press = modifierPress else { return }
        modifierGeneration &+= 1
        modifierPress = nil
        holdTask?.cancel()
        holdTask = nil
        if press.started { reportInterruptedHold(press.binding.id) }
    }

    private func reportInterruptedHold(_ id: UUID) {
        AppDiagnostics.log(.shortcut, "hold.interrupted", ["binding": id.uuidString])
        if let onInterruptedHold { onInterruptedHold(id) } else { handler?(id, false) }
    }

    /// Poll only while one of our keys is down. Never synthesize a toggle press
    /// after a lost release, or transcribe a modifier hold whose release is uncertain.
    private func ensureReleaseWatch() {
        guard releaseWatch == nil else { return }
        releaseWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self else { return }
                checkForMissedReleases()
                if carbonDown.isEmpty, modifierPress == nil {
                    releaseWatch = nil
                    return
                }
            }
        }
    }

    private func checkForMissedReleases() {
        if let press = modifierPress, !press.modifier.isCurrentlyIsolated {
            // The physical snapshot can lead queued events. Resample on the next
            // tick before treating a real queued release as a lost one.
            if suspectedLostModifier == modifierGeneration { interruptModifier() }
            else { suspectedLostModifier = modifierGeneration }
        } else {
            suspectedLostModifier = nil
        }
        let released = carbonDown.filter { id in
            guard let binding = registrations[id]?.binding else { return false }
            return !PhysicalModifier.keyIsDown(binding.keyCode)
        }
        let missed = released.intersection(suspectedLostCarbon)
        suspectedLostCarbon = released.subtracting(missed)
        for id in missed {
            guard let binding = registrations[id]?.binding, carbonDown.remove(id) != nil else { continue }
            AppDiagnostics.log(.shortcut, "release.recovered", ["binding": binding.id.uuidString])
            handler?(binding.id, false)
        }
    }
}

/// ANSI virtual key codes and Apple's device-dependent NX modifier bits (IOLLEvent.h).
/// A generic flag alone cannot distinguish one side's release while the other side is held.
enum PhysicalModifier: UInt32 {
    case rightCommand = 54, leftCommand = 55, leftShift = 56, leftOption = 58
    case leftControl = 59, rightShift = 60, rightOption = 61, rightControl = 62, function = 63

    static let shortcutFlags: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]

    private var details: (flag: CGEventFlags, side: UInt64, otherSide: UInt64, opposite: Self?, label: String) {
        switch self {
        case .leftCommand: (.maskCommand, 0x0008, 0x0010, .rightCommand, "Left Command")
        case .rightCommand: (.maskCommand, 0x0010, 0x0008, .leftCommand, "Right Command")
        case .leftShift: (.maskShift, 0x0002, 0x0004, .rightShift, "Left Shift")
        case .rightShift: (.maskShift, 0x0004, 0x0002, .leftShift, "Right Shift")
        case .leftOption: (.maskAlternate, 0x0020, 0x0040, .rightOption, "Left Option")
        case .rightOption: (.maskAlternate, 0x0040, 0x0020, .leftOption, "Right Option")
        case .leftControl: (.maskControl, 0x0001, 0x2000, .rightControl, "Left Control")
        case .rightControl: (.maskControl, 0x2000, 0x0001, .leftControl, "Right Control")
        case .function: (.maskSecondaryFn, 0, 0, nil, "Fn / Globe")
        }
    }

    var flag: CGEventFlags { details.flag }

    static func keyIsDown(_ code: UInt32) -> Bool {
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
    }

    func isDown(in flags: CGEventFlags) -> Bool {
        let (flag, side, otherSide, _, _) = details
        guard flags.contains(flag) else { return false }
        if side == 0 { return true }
        if flags.rawValue & (side | otherSide) != 0 { return flags.rawValue & side != 0 }
        // Some sources omit the device-dependent bits; query only this configured key.
        return Self.keyIsDown(rawValue)
    }

    func isIsolated(in flags: CGEventFlags) -> Bool {
        let (flag, side, otherSide, opposite, _) = details
        guard flags.intersection(Self.shortcutFlags) == flag, isDown(in: flags) else { return false }
        if let opposite, flags.rawValue & (side | otherSide) == 0 { return !Self.keyIsDown(opposite.rawValue) }
        return flags.rawValue & otherSide == 0
    }

    var isCurrentlyIsolated: Bool { isIsolated(in: CGEventSource.flagsState(.combinedSessionState)) }
    var label: String { details.label }
}
