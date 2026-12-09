import JsBaoClient

/// Signs the tests in as the test account, with no email, browser or simulator.
///
/// The account is `PRIMITIVE_TEST_EMAIL`, a `+primitivetest` address whose base
/// the app lists in `testAccountBaseEmails` and admits (an invitation, or a
/// public app). The server accepts the fixed code `000000` for it. `./test.sh`
/// exports the app's identity as `VITE_APP_ID`, `VITE_API_URL` and
/// `VITE_WS_URL` from the selected environment; a missing value fails with an
/// error naming the variable, and a refused sign-in with one naming the
/// address and the likely cause.
enum TestSignIn {
    /// A connected client signed in as the test account.
    ///
    /// It keeps its data in a SQLite file of its own under the temporary
    /// directory, so it can subscribe to and read a db3. Pass `.memory` for a
    /// client that never touches the disk; it cannot open a db3.
    static func client(storage: StorageConfig = TestStorage.scratch()) async throws -> JsBaoClient {
        try await TestBootstrap.client(TestEnvironment.fromEnvironment(), storage: storage)
    }

    /// Disconnects the client and drops its local state.
    static func tearDown(_ client: JsBaoClient) async {
        await client.destroy()
    }
}
