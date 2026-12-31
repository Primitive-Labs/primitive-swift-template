import Foundation
import JsBaoClient

/// The offline launch setting.
///
/// Off, opening the app needs a connection (an app already open works without
/// one). On, a signed-in member opens the app with no connection after Face ID,
/// Touch ID or the device passcode, reads and edits the db3s this device
/// holds, and the client sends the edits when the connection returns.
/// docs/README.md ("Offline launch") has the details.
enum OfflineLaunch {
    static let isEnabled = false
}

/// Where this launch is, with the offline launch setting on.
enum LaunchPhase: Equatable, Sendable {
    /// Waiting for a sign-in or the connection.
    case connecting
    /// Opened with no connection: the device's owner has to unlock it.
    case locked
    /// Connected once, or unlocked.
    case open
}

/// What `AppState.connectionStatus` reads after a change of the connection.
enum ConnectionStatusText {
    static let offline = "Offline"

    /// `offlineStart` is true from a launch that opened offline until its
    /// first connection: the client's retries in between still read "Offline".
    static func next(event: ConnectionStatus, offlineStart: Bool) -> String {
        switch event {
        case .connected: return "Connected"
        case .connecting: return offlineStart ? offline : "Connecting..."
        case .disconnected: return offlineStart ? offline : "Disconnected"
        }
    }
}
