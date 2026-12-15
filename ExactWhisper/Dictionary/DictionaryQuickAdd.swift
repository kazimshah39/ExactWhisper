import AppKit
import SwiftUI

/// A key panel that leaves the current app active. Ordering it out returns keyboard focus to that app.
@MainActor
final class DictionaryQuickAdd: NSObject, NSWindowDelegate {
    private var panel: QuickAddPanel?
    private var display: NSScreen?

    func toggle(save: @escaping (String, String) throws -> Void) {
        if panel != nil { hide(); return }
        let content = QuickAddForm(save: save) { [weak self] in self?.hide() }
        let host = NSHostingController(rootView: content)
        let window = QuickAddPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 188),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Add to Dictionary"
        window.identifier = NSUserInterfaceItemIdentifier("ExactWhisper.DictionaryQuickAdd")
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        window.isExcludedFromWindowsMenu = true
        window.contentViewController = host
        let pointer = NSEvent.mouseLocation
        display = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        // Hosting can resize the panel when it first lays out and when an error appears.
        host.view.layoutSubtreeIfNeeded()
        window.setContentSize(host.view.fittingSize)
        panel = window
        window.delegate = self
        center(window)
        window.makeKeyAndOrderFront(nil)
        // Never show an editor that can't take keyboard input.
        if !window.isKeyWindow { hide() }
    }

    func hide() {
        guard let window = panel else { return }
        panel = nil
        display = nil
        window.delegate = nil
        window.close()
    }

    private func center(_ window: NSWindow) {
        guard let frame = (display ?? window.screen ?? NSScreen.main)?.visibleFrame else { return }
        window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2,
                                      y: frame.midY - window.frame.height / 2))
    }

    func windowDidResize(_ notification: Notification) {
        if let panel { center(panel) }
    }

    func windowDidResignKey(_ notification: Notification) { hide() }
    func windowWillClose(_ notification: Notification) {
        panel = nil
        display = nil
    }
}

private final class QuickAddPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct QuickAddForm: View {
    let save: (String, String) throws -> Void
    let close: () -> Void
    @State private var from = ""
    @State private var to = ""
    @State private var error: String?
    @FocusState private var focused: Field?

    private enum Field { case from, to }
    private var canSave: Bool {
        !from.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Replace")
                    TextField("What ExactWhisper wrote", text: $from)
                        .accessibilityLabel("Replace")
                        .accessibilityIdentifier("dictionary.quickAdd.replace")
                        .focused($focused, equals: .from)
                        .onSubmit { focused = .to }
                }
                GridRow {
                    Text("With")
                    TextField("What it should write", text: $to)
                        .accessibilityLabel("With")
                        .accessibilityIdentifier("dictionary.quickAdd.with")
                        .focused($focused, equals: .to)
                        .onSubmit(submit)
                }
            }
            Text("Applies to future dictations.")
                .font(.caption).foregroundStyle(.secondary)
            if let error {
                Text(verbatim: error).font(.callout).foregroundStyle(.red)
                    .lineLimit(3)
                    .accessibilityIdentifier("dictionary.quickAdd.error")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                Button("Save", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                    .accessibilityIdentifier("dictionary.quickAdd.save")
            }
        }
        .padding(16)
        .frame(width: 380)
        .onExitCommand(perform: close)
        .onChange(of: from) { error = nil }
        .onChange(of: to) { error = nil }
        .task { focused = .from }
    }

    private func submit() {
        guard canSave else { return }
        do {
            try save(from, to)
            close()
        } catch {
            self.error = error.localizedDescription
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                .announcement: error.localizedDescription
            ])
        }
    }
}
