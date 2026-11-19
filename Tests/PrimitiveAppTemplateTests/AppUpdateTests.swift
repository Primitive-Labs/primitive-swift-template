import Foundation
import XCTest
import JsBaoClient
@testable import PrimitiveAppTemplate

/// The update banner's and gate's view state (`AppUpdateModel`), from plain
/// values: no server, so these run for every developer. The live cases
/// against a real policy are the scaffold suite's fixtures.
@MainActor
final class AppUpdateTests: XCTestCase {

    let policy = ClientPlatformVersions(
        latest: "3.0",
        minRecommended: "2.0",
        minRequired: "1.5",
        updateUrl: "https://example.com/update"
    )

    private func model(defaults: UserDefaults = TestApp.scratchDefaults(), appId: String = "app-a") -> AppUpdateModel {
        let model = AppUpdateModel(defaults: defaults)
        model.attach(appId: appId, appName: "Notes", read: { (.unknown, nil) }, fetch: {})
        return model
    }

    // MARK: - View state per status

    func testEachStatusGivesItsView() {
        let model = model()
        model.apply(status: .updateAvailable, policy: policy)
        XCTAssertEqual(model.notice?.kind, .available)
        XCTAssertNil(model.gate)

        model.apply(status: .updateRecommended, policy: policy)
        XCTAssertEqual(model.notice?.kind, .recommended)
        XCTAssertNil(model.gate)

        model.apply(status: .updateRequired, policy: policy)
        XCTAssertNil(model.notice)
        XCTAssertNotNil(model.gate)

        for status in [AppVersionStatus.current, .unknown] {
            model.apply(status: status, policy: policy)
            XCTAssertNil(model.notice, "\(status)")
            XCTAssertNil(model.gate, "\(status)")
        }
    }

    func testWordingCarriesTheAppName() {
        let model = model()
        model.apply(status: .updateAvailable, policy: policy)
        XCTAssertEqual(model.notice?.message, "A new version of Notes is available.")
        model.apply(status: .updateRecommended, policy: policy)
        XCTAssertEqual(model.notice?.message, "An update to Notes is recommended.")
        model.apply(status: .updateRequired, policy: policy)
        XCTAssertEqual(model.gate?.title, "Update required")
        XCTAssertEqual(
            model.gate?.message,
            "This version of Notes is no longer supported. Install the latest version to continue."
        )
    }

    func testUpdateURLComesFromThePolicyOrIsAbsent() {
        let model = model()
        let url = URL(string: "https://example.com/update")
        model.apply(status: .updateAvailable, policy: policy)
        XCTAssertEqual(model.notice?.updateURL, url)
        model.apply(status: .updateRequired, policy: policy)
        XCTAssertEqual(model.gate?.updateURL, url)

        for value in [nil, "", "   ", "not a url", "https://"] as [String?] {
            let entry = ClientPlatformVersions(latest: "3.0", minRecommended: "2.0", updateUrl: value)
            model.apply(status: .updateAvailable, policy: entry)
            XCTAssertNotNil(model.notice, "\(String(describing: value))")
            XCTAssertNil(model.notice?.updateURL, "\(String(describing: value))")
            model.apply(status: .updateRequired, policy: entry)
            XCTAssertNil(model.gate?.updateURL, "\(String(describing: value))")
        }
    }

    // MARK: - Dismissal

    func testDismissClearsTheNoticeAndSurvivesANewModel() {
        let defaults = TestApp.scratchDefaults()
        let first = model(defaults: defaults)
        first.apply(status: .updateAvailable, policy: policy)
        first.dismiss()
        XCTAssertNil(first.notice)

        let second = model(defaults: defaults)
        second.apply(status: .updateAvailable, policy: policy)
        XCTAssertNil(second.notice)
    }

    func testANewReasonBringsTheNoticeBack() {
        let defaults = TestApp.scratchDefaults()
        let model = model(defaults: defaults)
        model.apply(status: .updateAvailable, policy: policy)
        model.dismiss()

        let raisedLatest = ClientPlatformVersions(latest: "4.0", minRecommended: "2.0", minRequired: "1.5")
        model.apply(status: .updateAvailable, policy: raisedLatest)
        XCTAssertEqual(model.notice?.kind, .available)

        model.apply(status: .updateRecommended, policy: raisedLatest)
        XCTAssertEqual(model.notice?.kind, .recommended, "a move from available to recommended")
        model.dismiss()
        XCTAssertNil(model.notice)

        let raisedRecommended = ClientPlatformVersions(latest: "4.0", minRecommended: "2.5", minRequired: "1.5")
        model.apply(status: .updateRecommended, policy: raisedRecommended)
        XCTAssertEqual(model.notice?.kind, .recommended)

        // A dismissal replaces what was stored.
        XCTAssertEqual(
            defaults.stringArray(forKey: AppUpdateModel.dismissalKey(appId: "app-a")),
            ["recommended:2.0:4.0"]
        )
    }

    func testDismissalsArePerApp() {
        let defaults = TestApp.scratchDefaults()
        let a = model(defaults: defaults, appId: "app-a")
        a.apply(status: .updateAvailable, policy: policy)
        a.dismiss()

        let b = model(defaults: defaults, appId: "app-b")
        b.apply(status: .updateAvailable, policy: policy)
        XCTAssertNotNil(b.notice)
    }

    func testAStoredDismissalThatIsNotAStringArrayIsNothing() {
        let defaults = TestApp.scratchDefaults()
        defaults.set(["available:3.0": true], forKey: AppUpdateModel.dismissalKey(appId: "app-a"))
        let model = model(defaults: defaults)
        model.apply(status: .updateAvailable, policy: policy)
        XCTAssertNotNil(model.notice)
        XCTAssertEqual(AppUpdateModel.storedReasons("available:3.0"), [])
        XCTAssertEqual(AppUpdateModel.storedReasons([1, 2]), [])
    }

    func testRequiredShowsNoNoticeAndLeavingItShowsTheNoticeAgain() {
        let model = model()
        model.apply(status: .updateRequired, policy: policy)
        XCTAssertNil(model.notice)
        model.apply(status: .updateAvailable, policy: policy)
        XCTAssertEqual(model.notice?.kind, .available)
    }

    // MARK: - Reads

    func testAnOlderReadDoesNotOverwriteANewerOne() {
        let model = model()
        let older = model.nextReadToken()
        let newer = model.nextReadToken()
        model.apply(status: .updateRequired, policy: policy, token: newer)
        model.apply(status: .updateAvailable, policy: policy, token: older)
        XCTAssertEqual(model.status, .updateRequired)
    }

    func testTheGatePollRunsOnlyWhileRequired() async throws {
        let interval = 0.1
        let model = AppUpdateModel(defaults: TestApp.scratchDefaults(), gatePollInterval: interval)
        final class Source { var status = AppVersionStatus.updateRequired; var reads = 0 }
        let source = Source()
        model.attach(appId: "app-a", appName: "Notes", read: {
            source.reads += 1
            return (source.status, nil)
        }, fetch: {})
        try await eventually("the gate is up") { model.gate != nil }
        let before = source.reads
        try await eventually("the gate polls", timeout: 5) { source.reads >= before + 2 }

        source.status = .current
        try await eventually("the gate lifts", timeout: 5) { model.gate == nil }
        let stopped = source.reads
        try await Task.sleep(nanoseconds: UInt64(interval * 2.5 * 1_000_000_000))
        XCTAssertEqual(source.reads, stopped, "no read after the status left updateRequired")

        // No poll runs for any other status.
        for status in [AppVersionStatus.current, .unknown, .updateAvailable, .updateRecommended] {
            model.apply(status: status, policy: nil)
        }
        try await Task.sleep(nanoseconds: UInt64(interval * 2.5 * 1_000_000_000))
        XCTAssertEqual(source.reads, stopped)
    }

    // MARK: - Version

    func testDebugAppVersionReadsTheEnvironment() {
        XCTAssertEqual(AppConfig.debugAppVersion(environment: ["PRIMITIVE_APP_VERSION": " 2.5 \n"]), "2.5")
        XCTAssertNil(AppConfig.debugAppVersion(environment: [:]))
        XCTAssertNil(AppConfig.debugAppVersion(environment: ["PRIMITIVE_APP_VERSION": "  "]))
    }

    func testClientOptionsCarryTheGivenVersion() {
        let config = AppConfig(appId: "app-a", appName: "Notes")
        XCTAssertEqual(AppState.clientOptions(config: config, storage: .memory, appVersion: "2.5").appVersion, "2.5")
        XCTAssertNil(AppState.clientOptions(config: config, storage: .memory, appVersion: nil).appVersion)
    }
}
