import Foundation

/// The screen `AuthGate` shows. The choice is made here rather than in the
/// view, so a test can drive it.
enum LaunchScreen: Equatable, Sendable {
    case initializing
    case restoring
    case login
    /// The app opened with no connection and is locked.
    case unlock
    case content
    case error(String)
    case connecting

    static func resolve(
        isInitialized: Bool,
        errorMessage: String?,
        isAuthRestoring: Bool,
        isAuthenticated: Bool,
        isConnected: Bool,
        hasConnectedOnce: Bool,
        offlineLaunch: Bool,
        launchPhase: LaunchPhase
    ) -> LaunchScreen {
        guard isInitialized else { return .initializing }
        guard isAuthenticated else { return isAuthRestoring ? .restoring : .login }
        if offlineLaunch {
            if launchPhase == .locked { return .unlock }
            if launchPhase == .open { return .content }
        } else if isConnected || hasConnectedOnce {
            return .content
        }
        if let errorMessage { return .error(errorMessage) }
        return .connecting
    }

    /// The screen for the app's state. `hasConnectedOnce`: connected at least
    /// once since the sign-in, so the app stays up when the connection drops.
    @MainActor
    static func resolve(for appState: AppState, hasConnectedOnce: Bool) -> LaunchScreen {
        resolve(
            isInitialized: appState.isInitialized,
            errorMessage: appState.errorMessage,
            isAuthRestoring: appState.auth.isAuthRestoring,
            isAuthenticated: appState.auth.isAuthenticated,
            isConnected: appState.isConnected,
            hasConnectedOnce: hasConnectedOnce,
            offlineLaunch: appState.config?.offlineLaunch ?? false,
            launchPhase: appState.launchPhase
        )
    }
}
