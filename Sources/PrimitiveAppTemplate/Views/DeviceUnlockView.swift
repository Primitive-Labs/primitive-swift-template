import SwiftUI

/// The screen of an app opened with no connection, until the device's owner
/// unlocks it or the connection returns. It asks as it appears and again on
/// each tap of Unlock.
struct DeviceUnlockView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("You're offline")
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button("Unlock") {
                Task { await appState.unlock() }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("primitive.unlock.button")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await appState.unlock() }
    }

    private var message: String {
        appState.unlockFailed
            ? "Couldn't confirm it's you. Try again, or connect to the internet to open the app."
            : "Unlock to see what's stored on this device."
    }
}
