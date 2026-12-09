import Foundation
import XCTest
import JsBaoClient
@testable import PrimitiveAppTemplate

/// A db3 on the server for a test that needs one, created as the test account.
///
/// It is of the type `PRIMITIVE_TEST_DB3_TYPE` names, or untyped when that is
/// unset. An app that keeps untyped creates to admins
/// (`untypedDb3Create = "admins"` in `app.toml`, which `primitive init` sets
/// on an app with a web client) refuses the untyped create for the test
/// account; the test is then skipped with a message saying how to run it.
@MainActor
enum TestDb3 {
    /// The db3 type to create, from `PRIMITIVE_TEST_DB3_TYPE`; `nil` for untyped.
    static func type(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let value = environment["PRIMITIVE_TEST_DB3_TYPE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// Create a db3 titled `title` and wait until the server has it.
    ///
    /// A role refusal of an untyped create tears `app` down and throws
    /// `XCTSkip`; any other refusal throws ``TestDb3Error`` naming the
    /// server's code.
    static func create(in app: AppState, title: String) async throws -> Db3Info {
        let client = try XCTUnwrap(app.client)
        let type = type()
        let info = try await client.db3.create(title: title, type: type, allowUnknownType: type != nil)
        do {
            // `get` waits for the create to reach the server and throws its refusal.
            _ = try await client.db3.get(info.id)
        } catch let error as HttpError {
            await client.db3.cancelPendingCreate(info.id, evictLocal: true)
            if type == nil && error.serverCode == JsBaoErrorCode.db3CreateRoleRequired.rawValue {
                await TestApp.tearDown(app)
                throw XCTSkip(
                    "This app keeps untyped db3 creates to admins (untypedDb3Create = \"admins\" in app.toml), "
                        + "so the test account cannot create the db3 this test needs. To run it, set "
                        + "PRIMITIVE_TEST_DB3_TYPE to a db3 type of this app that members may create."
                )
            }
            throw TestDb3Error(type: type, status: error.status, code: error.serverCode, message: error.serverMessage ?? error.message)
        }
        return info
    }
}

/// The server refused a test's db3 create for a reason other than an
/// untyped create kept to admins.
struct TestDb3Error: Error, CustomStringConvertible {
    let type: String?
    let status: Int
    let code: String?
    let message: String

    var description: String {
        let what = type.map { "a db3 of type \($0)" } ?? "an untyped db3"
        var text = "The server refused the test account's create of \(what): \(status) \(code ?? "") \(message)"
        if code == "DB3_TYPE_NOT_FOUND" {
            text += ". PRIMITIVE_TEST_DB3_TYPE must name a db3 type of this app."
        }
        return text
    }
}
