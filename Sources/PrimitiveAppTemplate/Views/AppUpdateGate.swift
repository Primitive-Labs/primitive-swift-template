import SwiftUI

/// The "update required" gate: while `AppUpdateModel.gate` is set it takes
/// the whole window in place of the app's content. It cannot be dismissed;
/// with an `updateUrl` in the policy it has one Update button that opens it.
/// It goes away by itself when the status leaves `updateRequired`.
struct AppUpdateGate: View {
    let gate: AppUpdateGateState
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.app.fill")
                .font(.system(size: 56))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
            Text(gate.title)
                .font(.title2)
                .fontWeight(.semibold)
                .accessibilityIdentifier("primitive.appUpdate.gate.title")
            Text(gate.message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if let url = gate.updateURL {
                Button("Update") { openURL(url) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("primitive.appUpdate.gate.update")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

extension View {
    /// Show `AppUpdateGate` instead of this view while `model` requires an
    /// update. Replacing the content (not covering it) takes down any sheet
    /// or alert it presented and stops link routing until the gate lifts.
    ///
    /// To remove the gate, delete this file and its `.appUpdateGate` line in
    /// `ContentView`.
    func appUpdateGate(_ model: AppUpdateModel) -> some View {
        modifier(AppUpdateGateModifier(model: model))
    }
}

private struct AppUpdateGateModifier: ViewModifier {
    @ObservedObject var model: AppUpdateModel

    func body(content: Content) -> some View {
        if let gate = model.gate {
            AppUpdateGate(gate: gate)
        } else {
            content
        }
    }
}
