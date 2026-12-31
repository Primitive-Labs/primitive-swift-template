import Foundation
import Security
import XCTest
import JsBaoClient
@testable import PrimitiveAppTemplate

/// An `AppState` the way the app builds one, against the test backend.
@MainActor
enum TestApp {
    /// The test backend as the app's configuration. `offlineLaunch` is passed
    /// here rather than read from `OfflineLaunch.isEnabled`, so the tests pass
    /// whichever way your app sets it.
    static func config(oauthRedirectUri: String? = nil, webUrl: String? = nil, offlineLaunch: Bool = false) throws -> AppConfig {
        let env = try TestEnvironment.fromEnvironment()
        return AppConfig(
            appId: env.appId,
            appName: "Template tests",
            serverUrl: env.apiUrl,
            webUrl: webUrl,
            oauthRedirectUri: oauthRedirectUri,
            offlineLaunch: offlineLaunch
        )
    }

    /// A fresh, signed-out app with its own defaults and its own on-disk
    /// store, as the app keeps one (a db3 opens only on disk).
    static func initialized(config: AppConfig? = nil) async throws -> AppState {
        let config = try config ?? self.config()
        try requireNoGrantASignOutRemoves(appId: config.appId)
        let appState = AppState(auth: auth())
        await appState.initialize(config: config, storage: scratchStorage())
        XCTAssertTrue(appState.isInitialized)
        return appState
    }

    /// A fresh app signed in as the test account with the emailed-code flow,
    /// and connected.
    static func signedIn(config: AppConfig? = nil) async throws -> AppState {
        let appState = try await initialized(config: config)
        let email = try TestEnvironment.fromEnvironment().email
        await appState.auth.verifyOtp(email: email, code: TestEnvironment.otpCode)
        if let failure = appState.auth.authFailure {
            throw TestBootstrapError.signInFailed(email: email, underlying: failure.error ?? AuthError(message: failure.message))
        }
        try await eventually("signed in") { appState.auth.isAuthenticated }
        await appState.connectClient()
        XCTAssertTrue(appState.isConnected, appState.errorMessage ?? "not connected")
        return appState
    }

    /// Sign out and drop the client.
    static func tearDown(_ appState: AppState) async {
        if appState.auth.isAuthenticated { await appState.signOut() }
        await appState.client?.destroy()
    }

    /// A SQLite file of its own under the temporary directory.
    static func scratchStorage() -> StorageConfig {
        TestStorage.scratch()
    }

    /// The sign-in model every test's app is built with: its own defaults, and
    /// a sign-out that leaves the app's offline grant. A Mac keeps one per app
    /// in the login keychain, so it may be the one of the app you run there.
    static func auth() -> AuthModel {
        let auth = AuthModel(defaults: scratchDefaults())
        auth.logoutOptions.revokeOffline = false
        return auth
    }

    /// The keychains the check below reads; nil for your own. The template's
    /// repository points it at a keychain made for its tests.
    static var searchedKeychains: [Any]?

    /// Refuse to run beside an offline grant the app stored with
    /// `retention.preserveOnSignOut: false`: the client removes that one at
    /// every sign-out, a test's too, whatever `logoutOptions` says. Reads no
    /// secret, so the system asks nothing.
    static func requireNoGrantASignOutRemoves(appId: String) throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.primitive.\(appId).offline",
            kSecAttrAccount as String: "grant.removeAtSignOut",
        ]
        if let searchedKeychains { query[kSecMatchSearchList as String] = searchedKeychains }
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess { throw GrantAtRisk(appId: appId) }
    }

    /// A `UserDefaults` of its own, so per-device facts never leak between tests.
    static func scratchDefaults() -> UserDefaults {
        let name = "template-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

/// This Mac holds an offline grant that a test's sign-out would remove.
struct GrantAtRisk: Error, CustomStringConvertible {
    let appId: String
    var description: String {
        "This Mac's keychain holds an offline grant of the app \(appId) that every sign-out removes, a test's too. "
            + "Sign out of the app on this Mac first, or run the tests against another app."
    }
}

/// Wait until `condition` holds, failing with `what` after `timeout` seconds.
@MainActor
func eventually(
    _ what: String,
    timeout: TimeInterval = 15,
    _ condition: @MainActor () async throws -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while try await !condition() {
        guard Date() < deadline else {
            throw TimedOut(what: what)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
}

/// `eventually` gave up.
struct TimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "Timed out waiting for: \(what)" }
}
