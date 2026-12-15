import AppKit
import SwiftUI

@MainActor
final class DictationIndicator {
    private let display = IndicatorDisplay()
    private var panel: NSPanel?
    private var screenID: NSNumber?
    private var dismissal: Task<Void, Never>?
    private var pointerTracking: Task<Void, Never>?
    private var returnFocusTo: NSRunningApplication?
    private var activationObserver: (any NSObjectProtocol)?
    init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.returnFocusTo = app }
        }
    }

    isolated deinit {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
    }

    func show(_ notice: DictationController.Notice?, controller: DictationController?) {
        dismissal?.cancel()
        pointerTracking?.cancel()
        guard let notice, let controller else {
            panel?.orderOut(nil)
            display.notice = nil
            display.icon = nil
            display.level = nil
            screenID = nil
            return
        }

        let window = panel ?? makePanel()
        let frontmost = NSWorkspace.shared.frontmostApplication
        if !window.isVisible || notice.phase == .recording {
            returnFocusTo = frontmost
            display.icon = frontmost?.icon
            screenID = activeScreen(for: frontmost)?.deviceDescription[screenNumber] as? NSNumber
        }
        let screen = NSScreen.screens.first { $0.deviceDescription[screenNumber] as? NSNumber == screenID }
            ?? activeScreen(for: frontmost)
        if let screen {
            let visible = screen.visibleFrame
            window.setFrame(Self.panelFrame(in: visible), display: false)
            let width = window.frame.width
            display.maxWidth = max(1, width - 24)
        }
        display.level = notice.phase == .recording ? { [weak controller] in controller?.microphoneLevel ?? 0 } : nil
        display.retry = { [weak controller] id, click in controller?.retrySlowDictation(id, click: click) }
        display.notice = notice
        display.cancel = { [weak self, weak controller] in
            let previous = self?.returnFocusTo
            controller?.cancelDictation(source: "indicator")
            // Some macOS versions activate an accessory app on a panel click.
            // Give focus back only if this click actually took it.
            if NSApp.isActive, NSApp.activationPolicy() == .accessory,
               let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previous.activate()
            }
        }
        display.hovered = false
        window.ignoresMouseEvents = true
        if !window.isVisible { window.orderFrontRegardless() }
        if notice.canCancel {
            let width = min(notice.phase.pillWidth, display.maxWidth)
            let height: CGFloat = notice.phase == .fallback || notice.phase == .slow ? 54 : 36
            updateHitTesting(of: window, width: width, height: height)
            pointerTracking = Task { [weak self, weak window] in
                // The hosting panel is wider than the visible pill for transitions and shadow.
                // Do not let its transparent area intercept clicks intended for the target app.
                while !Task.isCancelled, let self, let window {
                    self.updateHitTesting(of: window, width: width, height: height)
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }
        }

        if notice.phase == .message {
            dismissal = Task { [weak controller] in
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled {
                    AppDiagnostics.log(.indicator, "message.timeout")
                    controller?.dismissNotice()
                }
            }
        }
    }

    static func panelFrame(in visible: CGRect) -> CGRect {
        let height: CGFloat = 98
        let width = min(400, visible.width)
        return CGRect(x: visible.midX - width / 2, y: visible.maxY - 20 - height, width: width, height: height)
    }

    private func updateHitTesting(of window: NSPanel, width: CGFloat, height: CGFloat) {
        let frame = window.frame
        let hit = CGRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height)
        let hovered = hit.contains(NSEvent.mouseLocation)
        if display.hovered != hovered { display.hovered = hovered }
        if window.ignoresMouseEvents == hovered { window.ignoresMouseEvents = !hovered }
    }

    private let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")

    private func activeScreen(for app: NSRunningApplication?) -> NSScreen? {
        let screens = NSScreen.screens
        if screens.count > 1, let app, let primary = screens.first,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
           let bounds = windows.first(where: {
               $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier
                   && $0[kCGWindowLayer as String] as? Int == 0
           })?[kCGWindowBounds as String] as? [String: Any],
           var frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) {
            // Window Server uses the top of the primary display as y=0; AppKit uses the bottom.
            frame.origin.y = primary.frame.maxY - frame.maxY
            func coveredArea(on screen: NSScreen) -> CGFloat {
                let intersection = frame.intersection(screen.frame)
                return intersection.isNull ? 0 : intersection.width * intersection.height
            }
            if let best = screens.max(by: { coveredArea(on: $0) < coveredArea(on: $1) }),
               coveredArea(on: best) > 0 { return best }
        }
        return screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
    }

    private func makePanel() -> NSPanel {
        let window = IndicatorPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 98),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isMovable = false
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = true
        window.title = "ExactWhisper Dictation"
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        // Draw the shadow around the painted capsule, not the transparent hosting panel.
        window.hasShadow = false
        window.level = .floating
        window.isExcludedFromWindowsMenu = true
        window.sharingType = .none
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = IndicatorHostingView(rootView: IndicatorView(display: display))
        host.sizingOptions = []
        window.contentView = host
        panel = window
        return window
    }
}

private final class IndicatorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class IndicatorHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor @Observable
private final class IndicatorDisplay {
    var notice: DictationController.Notice?
    var icon: NSImage?
    var maxWidth: CGFloat = 376
    var hovered = false
    @ObservationIgnored var level: (() -> Double)?
    @ObservationIgnored var cancel: (() -> Void)?
    @ObservationIgnored var retry: ((UUID, InsertionTarget.Interaction?) -> Void)?
}

private struct IndicatorView: View {
    let display: IndicatorDisplay

    var body: some View {
        Group {
            if let notice = display.notice {
                IndicatorPill(notice: notice, icon: display.icon, maxWidth: display.maxWidth,
                    hovered: display.hovered, readLevel: { display.level?() ?? 0 }, cancel: { display.cancel?() },
                    retry: { id, click in display.retry?(id, click) })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }
}

/// A mouse click must not make a nonactivating accessory app the active app.
private struct IndicatorPanelButton: NSViewRepresentable {
    let title: String
    let identifier: String
    var prominent = false
    var tracksClick = false
    let action: (InsertionTarget.Interaction?) -> Void

    final class ButtonView: NSButton {
        var onAction: ((InsertionTarget.Interaction?) -> Void)?
        var tracksClick = false
        private var click: InsertionTarget.Interaction?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var needsPanelToBecomeKey: Bool { false }
        override func shouldDelayWindowOrdering(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            NSApp.preventWindowOrdering()
            if tracksClick, event.type == .leftMouseDown { click = .current() }
            defer { click = nil }
            super.mouseDown(with: event)
        }
        @objc func clicked() {
            let action = onAction
            let interaction = click
            DispatchQueue.main.async { action?(interaction) }
        }
    }

    func makeNSView(context: Context) -> ButtonView {
        let button = ButtonView(title: title, target: nil, action: #selector(ButtonView.clicked))
        button.target = button
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12, weight: prominent ? .semibold : .regular)
        return button
    }

    func updateNSView(_ button: ButtonView, context: Context) {
        button.title = title
        button.setAccessibilityIdentifier(identifier)
        button.tracksClick = tracksClick
        button.onAction = action
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ButtonView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

private struct IndicatorPill: View {
    let notice: DictationController.Notice
    let icon: NSImage?
    let maxWidth: CGFloat
    let hovered: Bool
    let readLevel: () -> Double
    let cancel: () -> Void
    let retry: (UUID, InsertionTarget.Interaction?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    var body: some View {
        ZStack {
            if let id = notice.retryID {
                slowFeedback(id)
            } else if notice.phase == .message || notice.phase == .fallback {
                feedback
            } else {
                compact
                    .frame(height: 36)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(notice.label)
                    .accessibilityValue(notice.engine ?? "")
                    .accessibilityHint(notice.message)
            }
        }
        .frame(width: min(notice.phase.pillWidth, maxWidth))
        .foregroundStyle(.white.opacity(0.86))
        .background(.black.opacity(0.85), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.15), lineWidth: 0.5).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        .contentShape(shape)
        .overlay {
            if notice.canCancel && notice.retryID == nil {
                IndicatorCancel(action: cancel)
                    .help([notice.engine, "Click to cancel"].compactMap { $0 }.joined(separator: "\n"))
            }
        }
        .scaleEffect(reduceMotion || revealed ? 1 : 0.94, anchor: .top)
        .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.12), value: notice.phase)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { revealed = true }
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: notice.phase.pillWidth == 360 ? 18 : 22)
    }

    private var compact: some View {
        HStack(spacing: 8) {
            if let icon {
                Image(nsImage: icon).resizable().frame(width: 14, height: 14)
                    .clipShape(.rect(cornerRadius: 3))
            } else if notice.phase == .recording {
                Circle().fill(.red).frame(width: 6, height: 6)

            }
            if notice.canCancel {
                ZStack {
                    if hovered {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    } else if notice.phase == .recording {
                        IndicatorWaveform(readLevel: readLevel)
                    } else if reduceMotion {
                        Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold))
                    } else {
                        ProgressView().controlSize(.mini).tint(.white.opacity(0.86))
                    }
                }
                .frame(width: notice.phase == .recording ? 23 : 16, height: 16)
            }
        }
    }

    private func slowFeedback(_ id: UUID) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(notice.message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            IndicatorPanelButton(title: "Retry Now", identifier: "dictation.retry", prominent: true, tracksClick: true) {
                retry(id, $0)
            }
            .help("Retry this recording with the same transcription choice.")
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                .accessibilityHidden(true)
                .frame(width: 28, height: 32)
                .overlay { IndicatorCancel(action: cancel).help("Cancel dictation") }
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
    }

    private var feedback: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.phase == .fallback ? "arrow.trianglehead.swap" : "text.bubble")
                .font(.system(size: 14, weight: .medium)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.label).font(.system(size: 12, weight: .semibold)).lineLimit(notice.phase == .fallback ? 2 : 1)
                    .accessibilityLabel(notice.engine.map { "\(notice.label). \($0)" } ?? notice.label)
                Text(notice.message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
            }
            Spacer(minLength: 0)
            if notice.phase == .fallback {
                Image(systemName: hovered ? "xmark" : "ellipsis").font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: notice.phase == .fallback ? 54 : 44)
    }
}

private extension DictationController.Notice.Phase {
    var pillWidth: CGFloat {
        switch self {
        case .recording: 69
        case .processing: 62
        case .message, .fallback, .slow: 360
        }
    }
}

/// Samples the existing mic meter only while the recording waveform is on screen.
private struct IndicatorWaveform: View {
    let readLevel: () -> Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var level: Double = 0

    var body: some View {
        HStack(spacing: 2) {
            ForEach(weights.indices, id: \.self) { index in
                Capsule().frame(width: 3, height: 3 + 13 * level * weights[index])
            }
        }
        .frame(height: 16)
        .task(id: reduceMotion) {
            if reduceMotion { level = 0; return }
            while !Task.isCancelled {
                let input = readLevel()
                withAnimation(.linear(duration: 0.05)) {
                    level += (input - level) * (input > level ? 0.65 : 0.28)
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private let weights = [0.58, 0.83, 1.0, 0.83, 0.58]
}

private struct IndicatorCancel: NSViewRepresentable {
    let action: () -> Void

    final class CancelButton: NSButton {
        var onCancel: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var needsPanelToBecomeKey: Bool { false }
        override func shouldDelayWindowOrdering(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            NSApp.preventWindowOrdering()
            super.mouseDown(with: event)
        }
        @objc func cancelRecording() {
            // Finish native mouse tracking before removing the button.
            DispatchQueue.main.async { [weak self] in self?.onCancel?() }
        }
    }

    func makeNSView(context: Context) -> CancelButton {
        let button = CancelButton(title: "", target: nil, action: #selector(CancelButton.cancelRecording))
        button.target = button
        button.isBordered = false
        button.setAccessibilityLabel("Cancel")
        return button
    }

    func updateNSView(_ button: CancelButton, context: Context) { button.onCancel = action }
}
