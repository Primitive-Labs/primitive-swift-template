import Foundation
import XCTest
import JsBaoClient
@testable import PrimitiveAppTemplate

/// Signing out against the test backend: what the app counts, when it asks
/// first, and what each answer does.
@MainActor
final class SignOutTests: XCTestCase {
    private struct Unreadable: Error {}

    func testTheCheckSumsTheUnsentEditsAndSaysWhenItCannotCount() async {
        let none = await SignOutCheck.evaluate { [] }
        XCTAssertEqual(none, .clear)
        let sent = await SignOutCheck.evaluate { [0, 0] }
        XCTAssertEqual(sent, .clear)
        let unsent = await SignOutCheck.evaluate { [2, 0, 3] }
        XCTAssertEqual(unsent, .unsent(5))
        let unknown = await SignOutCheck.evaluate { throw Unreadable() }
        XCTAssertEqual(unknown, .unknown)
    }

    func testSigningOutRemovesTheDataAndTheOfflineAccess() {
        let shipped = AuthModel(defaults: TestApp.scratchDefaults()).logoutOptions
        XCTAssertTrue(shipped.wipeLocal)
        XCTAssertTrue(shipped.revokeOffline)
        XCTAssertFalse(TestApp.auth().logoutOptions.revokeOffline, "a test leaves the grant of the app you run on this Mac")
    }

    func testWithNothingUnsentTheAppSignsOutWithoutAsking() async throws {
        let app = try await TestApp.signedIn()
        let info = try await TestDb3.create(in: app, title: "Template sign-out, sent")
        try await app.subscribe(db3: info.id).ready()
        let check = await app.signOutCheck()
        XCTAssertEqual(check, .clear)

        await app.requestSignOut()
        XCTAssertNil(app.signOutPrompt)
        XCTAssertFalse(app.auth.isAuthenticated)
        await app.client?.destroy()
    }

    func testUnsentEditsAreAskedAboutAndOnlyAConfirmationSignsOut() async throws {
        let app = try await TestApp.signedIn()
        let client = try XCTUnwrap(app.client)
        let info = try await TestDb3.create(in: app, title: "Template sign-out, unsent")
        try await app.subscribe(db3: info.id).ready()
        await client.setShouldConnect(false)
        try await eventually("disconnected") { !client.isConnected }
        try client.db3.records(info.id).put("Note", ["title": "one"])
        try client.db3.records(info.id).put("Note", ["title": "two"])

        await app.requestSignOut()
        XCTAssertEqual(app.signOutPrompt, .unsent(2))
        XCTAssertTrue(app.auth.isAuthenticated, "nobody is signed out before the answer")

        app.cancelSignOut()
        XCTAssertNil(app.signOutPrompt)
        XCTAssertTrue(app.auth.isAuthenticated)
        let kept = await app.signOutCheck()
        XCTAssertEqual(kept, .unsent(2))
        XCTAssertEqual(app.trackedDb3Ids, [info.id])

        await app.requestSignOut()
        await app.confirmSignOut().value
        XCTAssertNil(app.signOutPrompt)
        XCTAssertFalse(app.auth.isAuthenticated)
        await client.destroy()
    }
}
