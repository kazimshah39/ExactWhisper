import SwiftUI

/// Show only selectable engines in the menu. Keep a saved but unready
/// assignment outside it until the user sets it up or chooses a replacement.
struct EnginePicker: View {
    let title: String
    let controller: DictationController
    let readiness: ModelReadiness
    @Binding var selection: ModelChoice?
    var noneLabel: String?
    var excluding: ModelChoice?
    var availability: EnginePickerAvailability

    var body: some View {
        let options = EnginePickerOptions(controller: controller, readiness: readiness,
                                          availability: availability, excluding: excluding)
        let available = options.available
        Group {
            if let selection, !available.contains(selection) {
                LabeledContent(title) {
                    if available.isEmpty && noneLabel == nil {
                        Text("No options ready").foregroundStyle(.secondary)
                    } else {
                        Menu("Choose…") {
                            if let noneLabel { Button(noneLabel) { self.selection = nil } }
                            ForEach(available, id: \.self) { choice in
                                Button(controller.choiceName(choice)) { self.selection = choice }
                            }
                        }.accessibilityLabel("\(title): Choose an option")
                    }
                }
                Text(retainedMessage(selection)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("engine.retainedSelection")
            } else {
                Picker(title, selection: $selection) {
                    if let noneLabel { Text(noneLabel).tag(ModelChoice?.none) }
                    ForEach(available, id: \.self) { Text(controller.choiceName($0)).tag(Optional($0)) }
                }
            }
        }.task(id: options.checks) { await readiness.watch(options.checks, controller: controller) }
    }

    private func retainedMessage(_ choice: ModelChoice) -> String {
        let name = controller.choiceName(choice)
        let connection = controller.engine(for: choice)
        if connection?.needsDeepgramKey == true { return "Saved choice: \(name)" }
        guard let check = availability.check(for: choice, connection: connection) else {
            return "Saved choice: \(name)"
        }
        let status = readiness.status(check)
        if status == .checking { return "Checking \(name)…" }
        if check.isApple, check.checksLanguage {
            let tag = status.language ?? check.language ?? Locale.current.identifier(.bcp47)
            let language = Locale.current.localizedString(forIdentifier: tag) ?? tag
            return status.canDownload ? "\(name) needs setup for \(language)." : "\(name) isn’t ready for \(language)."
        }
        return status.canDownload ? "\(name) needs setup." : "\(name) isn’t ready."
    }
}

@MainActor
struct EnginePickerOptions {
    let checks: Set<ModelReadiness.Selection>
    let available: [ModelChoice]

    init(controller: DictationController, readiness: ModelReadiness,
         availability: EnginePickerAvailability, excluding: ModelChoice? = nil) {
        let entries = controller.choices().filter { $0 != excluding }.map { choice in
            (choice, availability.check(for: choice, connection: controller.engine(for: choice)))
        }
        checks = Set(entries.compactMap(\.1))
        available = entries.compactMap { choice, check in
            guard let check else { return choice }
            return readiness.status(check).allowsWorkflowEnablement ? choice : nil
        }
    }
}

/// Pickers with a recording or workflow language check Apple Speech for that
/// language. Recovery’s default has no language yet and checks for any ready one.
enum EnginePickerAvailability: Hashable {
    case language(String?)
    case recordingLanguage(String?)
    case anyReadyLanguage

    func check(for choice: ModelChoice, connection: EngineConnection?) -> ModelReadiness.Selection? {
        guard let connection else { return nil }
        if connection.officialPlugin == .deepgram {
            if case .recordingLanguage(let language) = self { return .init(choice: choice, language: language) }
            return nil
        }
        guard connection.kind == .apple || connection.officialPlugin?.isLocal == true else { return nil }
        switch self {
        case .recordingLanguage(let language): return .init(choice: choice, language: language)
        case .language(let language) where connection.kind == .apple: return .init(choice: choice, language: language)
        // In Workflows the language can be adjusted after picking a local plugin.
        case .language, .anyReadyLanguage: return .init(choice: choice, language: nil, checksLanguage: false)
        }
    }
}
