import AppKit
import SwiftUI

@MainActor @Observable
final class PermissionsSetup {
    enum Access: Equatable {
        case granted, missing, restart

        var title: String {
            switch self {
            case .granted: "Granted"
            case .missing: "Not allowed"
            case .restart: "Restart needed"
            }
        }
    }

    struct Snapshot: Equatable {
        var microphone: Access = .missing
        var accessibility: Access = .missing
        var keyboard: Access?
        var needsRestart: Bool { microphone == .restart || accessibility == .restart || keyboard == .restart }
    }

    private let controller: DictationController
    var presented = false
    private(set) var status = Snapshot()
    private(set) var requestingMicrophone = false
    private(set) var relaunchError: String?
    private var deferredThisRun = false
    private var openedKeyboardSettings = false
    private var keyboardGrantReported = false

    var canConfirmKeyboardGrant: Bool { openedKeyboardSettings && status.keyboard == .missing }
    var reviewTitle: String {
        if status.microphone != .granted { return "Set Up Microphone…" }
        if status.keyboard == .restart { return "Finish Shortcut Setup…" }
        if status.keyboard == .missing { return "Enable Single-Key Shortcuts…" }
        if status.accessibility != .granted { return "Enable Paste at Cursor…" }
        return "Review Permissions…"
    }

    init(controller: DictationController) { self.controller = controller }

    func refresh() {
        controller.refreshPermissionBindingsIfNeeded()
        let current = Snapshot(
            microphone: controller.microphoneAuthorized ? .granted : .missing,
            accessibility: controller.accessibilityAuthorized ? .granted : .missing,
            keyboard: controller.keyboardPermissionState.map { granted, operational in
                if operational { return .granted }
                // macOS can keep preflight false in the old process after its switch is enabled.
                return granted || keyboardGrantReported ? .restart : .missing
            }
        )
        if current != status {
            AppDiagnostics.log(.settings, "permissions.changed", ["microphone": current.microphone.title,
                "accessibility": current.accessibility.title, "keyboard": current.keyboard?.title ?? "notRequired"])
            status = current
        }
    }

    func offerIfNeeded() {
        refresh()
        if !deferredThisRun && (status.microphone != .granted || CommandLine.arguments.contains("--resume-permissions")) {
            presented = true
        }
    }

    func open() { refresh(); presented = true }

    func close() {
        deferredThisRun = true
        presented = false
    }

    func allowMicrophone() async {
        guard !requestingMicrophone else { return }
        if Microphone.denied { openPrivacy("Privacy_Microphone"); return }
        requestingMicrophone = true
        await controller.requestMicrophone()
        requestingMicrophone = false
        refresh()
    }

    func allowAccessibility() {
        controller.requestAccessibility()
        openPrivacy("Privacy_Accessibility")
        refresh()
    }

    func allowKeyboard() {
        openedKeyboardSettings = true
        controller.requestKeyboardPermission()
        openPrivacy("Privacy_ListenEvent")
        refresh()
    }

    func confirmKeyboardGrant() {
        guard canConfirmKeyboardGrant else { return }
        keyboardGrantReported = true
        refresh()
    }

    func relaunch() {
        guard status.needsRestart, !controller.busy else { return }
        // Start a bounded handoff rather than opening a second copy while this one still owns shortcuts.
        let task = Process()
        task.executableURL = URL(filePath: "/bin/sh")
        task.arguments = ["-c", "for i in $(seq 1 100); do if ! kill -0 \"$1\" 2>/dev/null; then exec /usr/bin/open \"$2\" --args --resume-permissions; fi; /bin/sleep 0.1; done", "exactwhisper-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        do {
            try task.run()
            presented = false
            // AppKit can defer termination while the SwiftUI sheet is attached.
            Task { @MainActor in
                for _ in 0..<40 {
                    if NSApp.windows.allSatisfy({ $0.attachedSheet == nil }) {
                        guard !controller.busy else { break }
                        NSApp.terminate(nil)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                task.terminate()
                relaunchError = controller.busy ? "Finish your dictation before restarting." :
                    "Couldn’t close the setup sheet. Quit ExactWhisper and open it again."
                presented = true
            }
        } catch {
            relaunchError = "Couldn’t restart automatically. Quit ExactWhisper and open it again."
        }
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct PermissionsSetupView: View {
    @Bindable var setup: PermissionsSetup
    let busy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(setup.status.microphone == .granted ? "Permissions" : "Get Started", systemImage: "waveform.circle.fill")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                row("Microphone", symbol: "mic", explanation: "Records only while a dictation is active.",
                    state: setup.status.microphone, actionTitle: Microphone.denied ? "Open Microphone Settings" : "Allow Microphone",
                    disabled: setup.requestingMicrophone) { Task { await setup.allowMicrophone() } }
                Divider()
                row("Paste at cursor", symbol: "text.cursor", explanation: "Optional. Uses Accessibility to insert text where you’re typing.",
                    state: setup.status.accessibility, actionTitle: "Open Accessibility Settings", action: setup.allowAccessibility)
                if let keyboard = setup.status.keyboard {
                    Divider()
                    row("Input Monitoring", symbol: "keyboard", explanation: "Detects supported single-key shortcuts. ExactWhisper doesn’t record typed text.",
                        state: keyboard, actionTitle: "Open Input Monitoring Settings", action: setup.allowKeyboard)
                    if setup.canConfirmKeyboardGrant {
                        Button("I Enabled Input Monitoring", action: setup.confirmKeyboardGrant)
                            .padding(.bottom, 10)
                    }
                }
            }
            .padding(.horizontal, 12)
            .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
            if setup.status.needsRestart {
                Text("Restart ExactWhisper to finish enabling single-key shortcuts.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error = setup.relaunchError { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                let canContinue = setup.status.microphone == .granted && !setup.status.needsRestart
                Button(canContinue ? "Done" : "Not Now", action: setup.close)
                    .keyboardShortcut(canContinue ? .defaultAction : .cancelAction)
                if setup.status.needsRestart {
                    Button("Quit & Relaunch", action: setup.relaunch).disabled(busy)
                }
            }
        }
        .padding(24)
        .frame(width: 580)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in setup.refresh() }
        .task {
            while !Task.isCancelled {
                setup.refresh()
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    private func row(_ title: String, symbol: String, explanation: String, state: PermissionsSetup.Access,
                     actionTitle: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(explanation).font(.callout).foregroundStyle(.secondary)
                Label(state.title, systemImage: state == .granted ? "checkmark.circle.fill" : "circle")
                    .font(.caption).foregroundStyle(state == .granted ? Color.green : Color.secondary)
            }
            Spacer(minLength: 4)
            if state == .missing { Button(actionTitle, action: action).disabled(disabled) }
        }
        .padding(.vertical, 12)
    }
}
