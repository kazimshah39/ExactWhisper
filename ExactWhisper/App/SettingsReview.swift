import SwiftUI

/// A focused review inside a Settings sheet. The action must succeed before the review closes.
struct SettingsReview: View {
    let title: String
    let detail: String
    let actionTitle: String
    var actionID = "settings.review.confirm"
    var disabled = false
    let close: () -> Void
    let action: () throws -> Void
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(detail).fixedSize(horizontal: false, vertical: true)
            if let error { Label(error, systemImage: "xmark.octagon").foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Button(actionTitle, role: .destructive) {
                    do { try action(); close() }
                    catch { self.error = error.localizedDescription }
                }.disabled(disabled).accessibilityIdentifier(actionID)
            }
        }.padding(22).frame(width: 440)
    }
}
