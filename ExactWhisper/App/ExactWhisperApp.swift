import AppKit
import SwiftUI

@main @MainActor
enum ExactWhisperApp {
    static func main() {
        AppDiagnostics.log(.app, "launch", [
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown",
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "pid": String(ProcessInfo.processInfo.processIdentifier), "logging": AppDiagnostics.savedMode.rawValue
        ])
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let settingsMinimum = NSSize(width: 790, height: 600)
    private let controller = DictationController()
    private let fileTranscription = FileTranscription()
    private lazy var permissions = PermissionsSetup(controller: controller)
    private var settingsWindow: NSWindow?
    private let indicator = DictationIndicator()
    private let quickAdd = DictionaryQuickAdd()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        controller.onNotice = { [weak self] notice in
            guard let self else { return }
            if notice?.canCancel == true { self.quickAdd.hide() }
            self.indicator.show(notice, controller: self.controller)
        }
        controller.onQuickAddDictionary = { [weak self] in self?.toggleQuickAdd() }
        controller.onDismissQuickAddDictionary = { [weak self] in self?.quickAdd.hide() }
        showSettings()
        permissions.offerIfNeeded()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppDiagnostics.log(.app, "activated")
        permissions.refresh()
        controller.history.refresh()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        AppDiagnostics.log(.app, "quit.completed")
        AppDiagnostics.shared.flush()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppDiagnostics.log(.app, "quit.requested", ["dictationBusy": String(controller.busy),
                                                   "fileBusy": String(fileTranscription.phase != nil)])
        guard controller.busy || fileTranscription.phase != nil else { return .terminateNow }
        controller.stop()
        fileTranscription.cancel()
        Task {
            await fileTranscription.waitForFinish()
            while controller.busy { try? await Task.sleep(for: .milliseconds(50)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === settingsWindow else { return }
        // `windowWillClose` runs before AppKit removes the window from the screen.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.settingsWindow?.isVisible != true else { return }
            _ = NSApp.setActivationPolicy(.accessory)
            AppDiagnostics.log(.app, "settings.closed", ["activationPolicy": String(NSApp.activationPolicy().rawValue)])
            self.controller.event("settingsClosed", ["policy": NSApp.activationPolicy().rawValue])
        }
    }

    private func toggleQuickAdd() {
        guard settingsWindow?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        quickAdd.toggle { [controller] from, to in
            try controller.saveDictionaryCorrection(from, to)
        }
    }

    private func showSettings() {
        quickAdd.hide()
        let isFirstShow = settingsWindow == nil
        let launchScreen = isFirstShow ? NSScreen.main : nil
        let window = settingsWindow ?? makeSettingsWindow()
        _ = NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        // Position only the new window; reopening Settings keeps the user's frame.
        if isFirstShow, let visibleFrame = (launchScreen ?? NSScreen.screens.first)?.visibleFrame {
            window.setFrameOrigin(NSPoint(
                x: visibleFrame.midX - window.frame.width / 2,
                y: visibleFrame.midY - window.frame.height / 2
            ))
        }
        window.makeKeyAndOrderFront(nil)
        controller.refreshRecovery()
        AppDiagnostics.log(.app, "settings.opened", ["firstShow": String(isFirstShow)])
        controller.event("settingsOpened", ["policy": NSApp.activationPolicy().rawValue, "pid": ProcessInfo.processInfo.processIdentifier])
    }

    private func makeSettingsWindow() -> NSWindow {
        let minimum = Self.settingsMinimum
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: minimum),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        let host = NSHostingController(rootView: SettingsView(controller: controller, permissions: permissions,
            fileTranscription: fileTranscription).frame(minWidth: minimum.width, minHeight: minimum.height))
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.title = "Settings"
        window.identifier = NSUserInterfaceItemIdentifier("ExactWhisper.Settings")
        window.contentMinSize = minimum
        // Hosting can replace the initial content size before its first layout.
        window.setContentSize(minimum)
        window.isReleasedWhenClosed = false
        window.delegate = self
        settingsWindow = window
        return window
    }

    private func installMenu() {
        let bar = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "ExactWhisper")
        appMenu.addItem(withTitle: "Quit ExactWhisper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        bar.addItem(appItem)
        bar.setSubmenu(appMenu, for: appItem)
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Settings", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        bar.addItem(fileItem)
        bar.setSubmenu(fileMenu, for: fileItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        bar.addItem(editItem)
        bar.setSubmenu(editMenu, for: editItem)
        NSApp.mainMenu = bar
    }
}
