import Combine
import Foundation
import SwiftUI
import os
import JsBaoClient

private let logger = Logger(subsystem: "com.primitivelabs.PrimitiveAppTemplate", category: "AppState")

/// The app's state: the client, its connection, the signed-in profile, the
/// db3s the app reads, and the two error channels.
///
/// `initialize()` builds the client from `primitive.json`, or for the app a
/// backend override names (`backend`); `AuthGate` calls
/// `connectClient()` once a user signs in. Add your own per-account state
/// here and clear it in `onSignedOut()`.
@MainActor
final class AppState: ObservableObject {

    // MARK: - Connection and profile

    @Published private(set) var isInitialized = false
    @Published private(set) var isConnected = false
    @Published private(set) var connectionStatus = "Disconnected"

    @Published private(set) var userName = ""
    @Published private(set) var userEmail = ""
    @Published private(set) var userAvatarUrl: String?

    // MARK: - Error channels
    //
    // `errorMessage` is the fatal channel: no configuration, no connection.
    // ContentView renders it as an alert the user dismisses.
    //
    // `transientError` is for a retryable failure (a write that threw, a link
    // with no route): a toast that dismisses itself. Set it through
    // `setTransientError(_:)` so the timer runs.
    @Published var errorMessage: String?
    @Published var transientError: String?

    // MARK: - Offline launch

    /// Where this launch is; `AuthGate` shows the unlock screen while it is
    /// `.locked`. Leaves `.connecting` only with the offline launch setting on.
    @Published private(set) var launchPhase: LaunchPhase = .connecting
    /// The last unlock was cancelled or failed.
    @Published private(set) var unlockFailed = false

    /// Asks the device's owner to confirm before an app opened offline shows
    /// its content; a test replaces it.
    var deviceUnlock: @MainActor () async -> Bool = { await DeviceUnlock.evaluate() }

    /// How long a launch with a stored session waits for the connection
    /// before it opens offline.
    var offlineLaunchWait: TimeInterval = 3

    /// The launch opened offline and has not connected since.
    private var startedOffline = false
    /// The profile on screen did not come from the server.
    private var needsServerProfile = false
    private var unlocking: Task<Bool, Never>?

    /// The question the Profile screen asks before a sign-out that would lose
    /// edits; nil when there is nothing to ask.
    @Published private(set) var signOutPrompt: SignOutCheck?
    /// Who `signOutPrompt` was asked: an answer signs out nobody else.
    private var signOutAskedUserId: String?

    private var transientErrorDismissTask: Task<Void, Never>?

    /// Show `message` in the toast and clear it after `seconds`. A newer
    /// message cancels the older one's timer.
    func setTransientError(_ message: String, dismissAfter seconds: Double = 4.0) {
        transientError = message
        transientErrorDismissTask?.cancel()
        transientErrorDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.transientError = nil
        }
    }

    // MARK: - Client

    let auth: AuthModel
    /// The update banner's and gate's state (`AppUpdateBanner`, `AppUpdateGate`).
    let appUpdate: AppUpdateModel
    private(set) var client: JsBaoClient?
    /// The build's own configuration (`primitive.json`), also when a backend
    /// override chose another app for the client.
    private(set) var config: AppConfig?

    /// What `JsBaoClient.resolveBackend` answered at launch: the app id and
    /// URLs the client was built with, and whether a backend override chose
    /// them. Nil before `initialize()`, and when its call site is deleted.
    private(set) var backend: ResolvedBackend?

    /// How long `connectClient()` waits for the socket before it reports
    /// "could not connect". The client keeps retrying behind it.
    var connectTimeout: TimeInterval = 10

    private var statusSubscription: EventSubscription?
    private var signOutSubscription: AnyCancellable?

    /// Bumped at every sign-out and at a sign-in over the session, so a
    /// `connectClient()` or an unlock still running for the session before
    /// publishes nothing.
    private var sessionGeneration = 0

    /// Set when `connectClient()` gave up waiting, so a later `.connected`
    /// finishes it.
    private var resumesConnectOnConnected = false

    init(auth: AuthModel = AuthModel(), appUpdate: AppUpdateModel = AppUpdateModel()) {
        self.auth = auth
        self.appUpdate = appUpdate
    }

    /// Build the client and start listening for sign-in. Loads
    /// `primitive.json` (from `configSearchPaths` when given) unless `config`
    /// is; `storage` is where the client keeps its local data. `appVersion`
    /// replaces the bundle version the client reports; by default it is
    /// `PRIMITIVE_APP_VERSION` in a debug build and nil otherwise.
    ///
    /// Before building the client it asks `JsBaoClient.resolveBackend`
    /// whether a backend override sends this version to another app, and
    /// builds the client with the answer (kept in `backend`). The first
    /// launch waits for one policy read, up to 10 seconds; later launches
    /// answer from the stored policy unless an override applies.
    func initialize(
        config: AppConfig? = nil,
        storage: StorageConfig = .sqlite(),
        configSearchPaths: [URL]? = nil,
        appVersion: String? = AppConfig.debugAppVersion()
    ) async {
        guard client == nil else { return }
        // One run at a time: a call made while a run is in flight (a second
        // window) waits for it. Unstructured, so a cancelled `.task` (a
        // closed window) does not cut the run short.
        if let running = initialization {
            await running.value
            return
        }
        let run = Task {
            await self.buildClient(config: config, storage: storage, configSearchPaths: configSearchPaths, appVersion: appVersion)
        }
        initialization = run
        await run.value
        initialization = nil
    }

    /// The `initialize()` run in flight, which later calls wait for.
    private var initialization: Task<Void, Never>?

    /// True while an `initialize()` run is in flight: at most the backend
    /// resolver's 10-second wait.
    var isInitializing: Bool { initialization != nil }

    private func buildClient(
        config: AppConfig?,
        storage: StorageConfig,
        configSearchPaths: [URL]?,
        appVersion: String?
    ) async {
        let resolved: AppConfig
        if let config {
            resolved = config
        } else {
            switch AppConfig.load(searchPaths: configSearchPaths) {
            case .failure(let error):
                logger.error("Config error: \(error.description, privacy: .public)")
                errorMessage = error.description
                return
            case .success(let loaded):
                resolved = loaded
            }
        }
        self.config = resolved

        let options = Self.clientOptions(config: resolved, storage: storage, appVersion: appVersion)
        // Backend overrides ([[clients.<platform>.backendOverrides]] in app.toml). Delete this line to always use primitive.json's values.
        backend = await JsBaoClient.resolveBackend(options: options)
        let client = JsBaoClient(options: backend?.applied(to: options) ?? options)
        // The app's web origin: incoming universal links are trusted from it,
        // and the client points an emailed link at its `/oauth/callback`.
        client.links.appBaseURL = AppConfig.linksBaseURL(webUrl: resolved.webUrl)
        // The default client the generated model facades read
        // (`Contact.findAll()`, `record.save(in:)`, `Contact.subscribe`).
        JsBaoClient.configureDefault(client)
        // Register every generated model, so a db3's records reach the
        // facades the moment it opens. Empty until bao-codegen.json names a
        // db3 type.
        GeneratedModels.register(on: client)
        self.client = client

        statusSubscription = client.observeOnMainActor(StatusChangedEvent.self) { [weak self] event in
            guard let self else { return }
            self.connectionStatus = ConnectionStatusText.next(event: event.status, offlineStart: self.startedOffline)
            switch event.status {
            case .connected:
                self.isConnected = true
                self.openConnected()
                if self.resumesConnectOnConnected || self.needsServerProfile {
                    self.resumesConnectOnConnected = false
                    Task { await self.connectClient() }
                }
            case .connecting:
                break
            case .disconnected:
                self.isConnected = false
            }
        }
        auth.attach(to: client)
        // Keyed by the client's app: with an override, its policy and the
        // dismissals made against it are the target app's.
        appUpdate.attach(to: client, appId: client.appId, appName: resolved.appName)
        signOutSubscription = auth.$isAuthenticated
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.resetSignedInState() }
            }
        auth.onSignInOverSession = { [weak self] in self?.signedInOverSession(anotherMember: $0) }
        isInitialized = true
    }

    /// The client options `initialize` builds the client with: a persisted
    /// session, the passkey relying party `webUrl` implies, and the app's
    /// `oauthRedirectUri` forwarded unchanged (nil unless the
    /// `PrimitiveOAuthRedirectURI` Info.plist key is set), and `appVersion`
    /// in place of the bundle version when given.
    static func clientOptions(
        config: AppConfig,
        storage: StorageConfig,
        appVersion: String? = AppConfig.debugAppVersion()
    ) -> JsBaoClientOptions {
        JsBaoClientOptions(
            apiUrl: config.serverUrl,
            wsUrl: config.wsUrl,
            appId: config.appId,
            token: nil,
            offline: false,
            globalAdminAppId: "global-admin-app",
            logLevel: .info,
            storageConfig: storage,
            auth: AuthConfig(
                persistJwtInStorage: true,
                storageKeyPrefix: config.appId,
                passkeyRpId: AppConfig.defaultPasskeyRpId(webUrl: config.webUrl),
                oauthRedirectUri: config.oauthRedirectUri
            ),
            // With offline launch on, the client has to notice the network's
            // return by itself, to refresh the session and send queued edits.
            // With it off the app connects at sign-in (`connectClient()`), and
            // before that there is nothing to reconnect.
            autoNetwork: config.offlineLaunch,
            appVersion: appVersion,
            performanceReporting: config.performanceReporting ? .on : .off
        )
    }

    // MARK: - Connect

    /// Connect the signed-in client and load the profile.
    ///
    /// Waits up to `connectTimeout`. When the socket is still down it sets
    /// `errorMessage` and returns; the client keeps retrying, and the
    /// connection arriving later runs this again, clears the error and loads
    /// the profile.
    ///
    /// With the offline launch setting on, a launch that restored a member
    /// waits `offlineLaunchWait` at most, and not at all when the client has
    /// already found the server unreachable; then it opens offline, locked,
    /// with no error.
    func connectClient() async {
        guard let client else { return }
        let generation = sessionGeneration
        let opensOffline = config?.offlineLaunch == true && auth.wasRestored && launchPhase == .connecting
        let wait = !opensOffline ? connectTimeout : client.authState.offline ? 0 : offlineLaunchWait
        let deadline = Date().addingTimeInterval(wait)
        if !client.isConnected {
            connectionStatus = ConnectionStatusText.next(event: .connecting, offlineStart: startedOffline)
        }

        // Not awaited: a stalled handshake can outlast the window, which the
        // wait below bounds. `setShouldConnect(true)` rather than `connect()`,
        // so a sign-in after a sign-out reconnects.
        Task { await client.setShouldConnect(true) }
        if startedOffline && !client.isConnected {
            // Already open offline: the connection finishes this when it comes.
            resumesConnectOnConnected = true
            return
        }
        let connected = await waitUntilConnected(client, generation: generation, deadline: deadline)
        guard generation == sessionGeneration else { return }
        guard connected else {
            resumesConnectOnConnected = true
            if opensOffline {
                // Every window runs this. One that waited longer leaves an app
                // that opened meanwhile as it is, locked or not.
                if launchPhase == .connecting && auth.wasRestored { openOffline(client) }
                if launchPhase != .connecting { return }
            }
            errorMessage = Self.connectionErrorMessage
            connectionStatus = "Error"
            return
        }
        resumesConnectOnConnected = false
        if errorMessage == Self.connectionErrorMessage { errorMessage = nil }
        isConnected = true
        openConnected()
        connectionStatus = "Connected"
        await refreshProfile()
    }

    /// The launch did not connect: lock the app over what the device holds.
    private func openOffline(_ client: JsBaoClient) {
        startedOffline = true
        needsServerProfile = true
        connectionStatus = ConnectionStatusText.offline
        // Who the member is, until their profile can be fetched.
        let claims = client.jwtPayload?["user"]?.objectValue ?? client.jwtPayload
        userEmail = client.offlineIdentity?.email ?? claims?["email"]?.stringValue ?? ""
        let name = client.offlineIdentity?.name ?? claims?["name"]?.stringValue ?? ""
        userName = name.isEmpty ? userEmail : name
        launchPhase = .locked
    }

    /// The connection is up: the app is open, whether it was locked or not.
    private func openConnected() {
        guard auth.isAuthenticated else { return }
        startedOffline = false
        if config?.offlineLaunch == true { launchPhase = .open }
        unlockFailed = false
        unlocking?.cancel()
    }

    /// Ask the device's owner to unlock an app opened offline. A cancelled or
    /// failed attempt leaves it locked and the member signed in.
    func unlock() async {
        guard launchPhase == .locked, unlocking == nil else { return }
        let generation = sessionGeneration
        let attempt = Task { await deviceUnlock() }
        unlocking = attempt
        let confirmed = await attempt.value
        unlocking = nil
        guard generation == sessionGeneration, launchPhase == .locked else { return }
        unlockFailed = !confirmed
        if confirmed { launchPhase = .open }
    }

    /// Someone signed in over a signed-in session, which `AuthGate` does not
    /// see. Another member starts afresh. A locked app opens as after any
    /// other sign-in: there is nobody left to ask for an unlock.
    private func signedInOverSession(anotherMember: Bool) {
        if anotherMember {
            resetSignedInState()
        } else if launchPhase == .locked {
            sessionGeneration += 1
            startedOffline = false
            launchPhase = .connecting
            unlockFailed = false
            unlocking?.cancel()
        } else {
            return
        }
        Task { await connectClient() }
    }

    /// Connect when a user is signed in and the socket is down; otherwise do
    /// nothing. `AuthGate` calls this when sign-in changes and each time it
    /// appears, so a sign-in that finished while the gate was off screen
    /// (the update gate replaces it) still connects when it comes back.
    ///
    /// With the offline launch setting on, the client connects by itself and
    /// may be up already; the profile is then still to be loaded.
    func connectIfSignedIn() async {
        guard auth.isAuthenticated else { return }
        if isConnected && !userEmail.isEmpty && !needsServerProfile { return }
        await connectClient()
    }

    static let connectionErrorMessage = "Connection error: could not connect"

    private func waitUntilConnected(_ client: JsBaoClient, generation: Int, deadline: Date) async -> Bool {
        while !client.isConnected {
            guard generation == sessionGeneration, Date() < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    /// Re-read the signed-in user's profile into `userName`, `userEmail` and
    /// `userAvatarUrl`. After a launch that opened offline it is read from the
    /// server, past the copy the device holds.
    func refreshProfile() async {
        guard let client else { return }
        let generation = sessionGeneration
        let fromServer = needsServerProfile
        let options = fromServer ? FetchCachedOptions(waitForLoad: .network) : nil
        var profile = try? await client.me.get(options: options)
        // A read still in flight for the previous account can answer this one.
        if let answered = profile, answered.userId != client.userId, generation == sessionGeneration {
            profile = try? await client.me.get(options: FetchCachedOptions(waitForLoad: .network))
        }
        guard let me = profile, generation == sessionGeneration, me.userId == client.userId else { return }
        if fromServer { needsServerProfile = false }
        userEmail = me.email
        userName = (me.name ?? "").isEmpty ? me.email : me.name ?? ""
        userAvatarUrl = me.avatarUrl
    }

    // MARK: - db3s

    private var db3Subscriptions: [Db3Subscription] = []

    /// The db3s this account has subscribed to through `subscribe(db3:)`.
    var trackedDb3Ids: [String] { Array(Set(db3Subscriptions.map(\.id))).sorted() }

    /// Subscribe to a db3 and keep the subscription until sign-out, which
    /// disposes it and evicts the db3 from this device.
    ///
    /// ```swift
    /// let notes = try appState.subscribe(db3: notesId)
    /// try await notes.ready()
    /// ```
    func subscribe(db3 id: String, options: Db3SubscribeOptions = Db3SubscribeOptions()) throws -> Db3Subscription {
        guard let client else { throw JsBaoError(code: .unavailable, message: "The client is not initialized") }
        let subscription = try client.db3.subscribe(id, options: options)
        db3Subscriptions.append(subscription)
        return subscription
    }

    // MARK: - Sign-out

    /// The user the client reports signed in; nil when nobody is.
    private var signedInUserId: String? {
        guard let client, client.authState.authenticated else { return nil }
        return client.userId
    }

    /// What signing out now would lose: the edits this device holds that the
    /// server does not have yet.
    func signOutCheck() async -> SignOutCheck {
        guard let client else { return .clear }
        return await SignOutCheck.evaluate { try await client.db3.stored().map(\.pendingWrites) }
    }

    /// What a Sign Out button calls. Signs out, or sets `signOutPrompt` when
    /// that would lose edits, and signs out once `confirmSignOut()` answers it.
    func requestSignOut() async {
        guard let userId = signedInUserId else { return await signOut() }
        let generation = sessionGeneration
        let check = await signOutCheck()
        guard generation == sessionGeneration, signedInUserId == userId else { return }
        if check == .clear {
            await signOut(userId)
        } else {
            signOutAskedUserId = userId
            signOutPrompt = check
        }
    }

    /// Sign out although `signOutPrompt` says what it loses. Does nothing when
    /// the question is gone, as when the session ended meanwhile, or when
    /// someone else than the member it was asked is signed in.
    @discardableResult
    func confirmSignOut() -> Task<Void, Never> {
        let asked = signOutAskedUserId
        cancelSignOut()
        return Task { if let asked { await signOut(asked) } }
    }

    /// Stay signed in.
    func cancelSignOut() {
        signOutPrompt = nil
        signOutAskedUserId = nil
    }

    /// Sign out without asking: dispose every tracked db3 subscription, evict
    /// those db3s from this device, then sign the client out, which removes
    /// the rest of the account's data and its offline access.
    ///
    /// With nobody signed in, as after the server ended the session, it
    /// removes nothing: the data waits for that member's next sign-in.
    func signOut() async {
        guard let userId = signedInUserId else { return auth.showSignedOut() }
        await signOut(userId)
    }

    /// Sign `userId` out. Stops as soon as someone else is signed in: what is
    /// on the device under their name is not `userId`'s to remove.
    private func signOut(_ userId: String) async {
        guard signedInUserId == userId else { return }
        let ids = trackedDb3Ids
        disposeDb3Subscriptions()
        if let client {
            for id in ids {
                guard signedInUserId == userId else { return }
                do {
                    try await client.db3.evict(id, options: Db3EvictOptions(force: true))
                } catch {
                    logger.error("Evicting \(id, privacy: .public) at sign-out: \(error.localizedDescription)")
                }
            }
        }
        await auth.logout(only: userId)
    }

    private func disposeDb3Subscriptions() {
        db3Subscriptions.forEach { $0.dispose() }
        db3Subscriptions = []
    }

    /// Runs whenever `auth` reports signed out, whichever path got there, and
    /// when another member signs in over the session.
    private func resetSignedInState() {
        sessionGeneration += 1
        resumesConnectOnConnected = false
        if startedOffline { connectionStatus = "Disconnected" }
        startedOffline = false
        needsServerProfile = false
        launchPhase = .connecting
        unlockFailed = false
        unlocking?.cancel()
        cancelSignOut()
        disposeDb3Subscriptions()
        userName = ""
        userEmail = ""
        userAvatarUrl = nil
        errorMessage = nil
        transientErrorDismissTask?.cancel()
        transientError = nil
        onSignedOut()
    }

    /// Clear your own per-account state here, so the next account to sign in
    /// starts empty. Runs too when that account signs in over this one.
    private func onSignedOut() {}
}
