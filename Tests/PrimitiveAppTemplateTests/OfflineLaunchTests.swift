import Foundation
import LocalAuthentication
import XCTest
import JsBaoClient
@testable import PrimitiveAppTemplate

/// The rules of an offline launch, with no backend: the setting, which screen
/// shows, what the status line says, and what the device unlock asks for.
@MainActor
final class OfflineLaunchTests: XCTestCase {
    // MARK: - The setting

    func testTheConfigurationTakesTheSettingFromOneConstant() throws {
        XCTAssertEqual(AppConfig(appId: "01APP", appName: "Notes").offlineLaunch, OfflineLaunch.isEnabled)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        try Data(#"{"appId":"01APP"}"#.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try AppConfig.load(searchPaths: [file], infoDictionary: nil).get().offlineLaunch, OfflineLaunch.isEnabled)
    }

    // MARK: - The screen

    private func screen(
        isInitialized: Bool = true, errorMessage: String? = nil, isAuthRestoring: Bool = false,
        isAuthenticated: Bool = true, isConnected: Bool = false, hasConnectedOnce: Bool = false,
        offlineLaunch: Bool, launchPhase: LaunchPhase = .connecting
    ) -> LaunchScreen {
        LaunchScreen.resolve(
            isInitialized: isInitialized, errorMessage: errorMessage, isAuthRestoring: isAuthRestoring,
            isAuthenticated: isAuthenticated, isConnected: isConnected, hasConnectedOnce: hasConnectedOnce,
            offlineLaunch: offlineLaunch, launchPhase: launchPhase
        )
    }

    func testALockedLaunchShowsTheUnlockScreenAndNeverTheContent() {
        for connectedOnce in [false, true] {
            for error in [nil, "an error"] {
                XCTAssertEqual(
                    screen(errorMessage: error, hasConnectedOnce: connectedOnce, offlineLaunch: true, launchPhase: .locked),
                    .unlock
                )
                XCTAssertEqual(
                    screen(errorMessage: error, hasConnectedOnce: connectedOnce, offlineLaunch: true, launchPhase: .open),
                    .content
                )
            }
        }
        XCTAssertEqual(screen(offlineLaunch: true), .connecting)
        XCTAssertEqual(screen(errorMessage: "down", offlineLaunch: true), .error("down"))
    }

    func testTheScreensBeforeSignInAreTheSameForEverySetting() {
        for offlineLaunch in [false, true] {
            for phase in [LaunchPhase.connecting, .locked, .open] {
                XCTAssertEqual(screen(isInitialized: false, offlineLaunch: offlineLaunch, launchPhase: phase), .initializing)
                XCTAssertEqual(
                    screen(isAuthRestoring: true, isAuthenticated: false, offlineLaunch: offlineLaunch, launchPhase: phase),
                    .restoring
                )
                XCTAssertEqual(screen(isAuthenticated: false, offlineLaunch: offlineLaunch, launchPhase: phase), .login)
            }
        }
    }

    func testWithTheSettingOffTheContentNeedsAConnection() {
        let rows: [(connected: Bool, once: Bool, error: String?, expected: LaunchScreen)] = [
            (true, false, nil, .content), (true, true, nil, .content), (true, true, "e", .content), (true, false, "e", .content),
            (false, true, nil, .content), (false, true, "e", .content),
            (false, false, "e", .error("e")), (false, false, nil, .connecting),
        ]
        for row in rows {
            XCTAssertEqual(
                screen(errorMessage: row.error, isConnected: row.connected, hasConnectedOnce: row.once, offlineLaunch: false),
                row.expected, "\(row)"
            )
        }
    }

    // MARK: - The status line

    func testTheStatusReadsOfflineThroughTheClientsRetries() {
        XCTAssertEqual(ConnectionStatusText.next(event: .connecting, offlineStart: true), "Offline")
        XCTAssertEqual(ConnectionStatusText.next(event: .disconnected, offlineStart: true), "Offline")
        XCTAssertEqual(ConnectionStatusText.next(event: .connected, offlineStart: true), "Connected")
        XCTAssertEqual(ConnectionStatusText.next(event: .connecting, offlineStart: false), "Connecting...")
        XCTAssertEqual(ConnectionStatusText.next(event: .disconnected, offlineStart: false), "Disconnected")
        XCTAssertEqual(ConnectionStatusText.next(event: .connected, offlineStart: false), "Connected")
    }

    // MARK: - The device unlock

    func testTheUnlockAsksForTheDeviceOwner() {
        XCTAssertEqual(DeviceUnlock.policy, .deviceOwnerAuthentication)
    }

    func testOnlyADeviceWithNoPasscodeOpensUnasked() {
        func reason(_ code: LAError.Code, domain: String = LAError.errorDomain) -> NSError {
            NSError(domain: domain, code: code.rawValue)
        }
        XCTAssertTrue(DeviceUnlock.opensUnasked(because: reason(.passcodeNotSet)))
        for code in [LAError.Code.notInteractive, .biometryLockout, .userCancel, .authenticationFailed] {
            XCTAssertFalse(DeviceUnlock.opensUnasked(because: reason(code)), "\(code)")
        }
        XCTAssertFalse(DeviceUnlock.opensUnasked(because: reason(.passcodeNotSet, domain: NSCocoaErrorDomain)))
        XCTAssertFalse(DeviceUnlock.opensUnasked(because: nil))
    }
}
