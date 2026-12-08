import Foundation
import JsBaoClient
import XCTest

/// A test client reading a db3 the app created: the same user on another device.
///
/// `TestSignIn.client()` keeps its data in a SQLite file of its own, so it can
/// subscribe to a synced db3 and read its local copy. A db3 opens only on disk.
@MainActor
final class SyncedDb3Tests: XCTestCase {
    func testATestClientSubscribesToAndReadsTheAppsDb3() async throws {
        let app = try await TestApp.signedIn()
        let info = try await TestDb3.create(in: app, title: "Template synced db3")
        let reader: JsBaoClient
        do {
            reader = try await TestSignIn.client()
        } catch {
            await TestApp.tearDown(app)
            throw error
        }
        do {
            let subscription = try reader.db3.subscribe(info.id)
            try await subscription.ready()
            let resident = try await reader.db3.state(info.id).resident
            XCTAssertTrue(resident, "the test client holds a readable copy of the db3")
            // A fresh db3 holds no records yet; the read answers from the local copy.
            XCTAssertEqual(try reader.db3.records(info.id).count("Note"), 0)
        } catch {
            await TestSignIn.tearDown(reader)
            await TestApp.tearDown(app)
            throw error
        }
        await TestSignIn.tearDown(reader)
        await TestApp.tearDown(app)
    }
}
