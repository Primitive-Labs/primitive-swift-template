import Combine
import Foundation
import JsBaoClient

/// Which banner the app shows: a newer build exists, or one is recommended.
enum AppUpdateNoticeKind: String, Sendable, Equatable {
    case available
    case recommended
}

/// What `AppUpdateBanner` shows: the wording and, when the platform's policy
/// names one, where the Update button goes.
struct AppUpdateNotice: Sendable, Equatable {
    let kind: AppUpdateNoticeKind
    let message: String
    let updateURL: URL?
}

/// What `AppUpdateGate` shows in place of the app while an update is required.
struct AppUpdateGateState: Sendable, Equatable {
    let title: String
    let message: String
    let updateURL: URL?
}

/// The update banner's and gate's state: the client's version status and the
/// platform's policy entry (`[clients.ios]` / `[clients.macos]` in `app.toml`),
/// and which banner reasons this device has dismissed.
///
/// `AppState` owns one and attaches it in `initialize()`. It is the only
/// place that talks to `client.appVersion`, and it keeps itself in step with
/// the policy, so the banner and the gate only read it and either view can be
/// deleted:
/// - every status notification re-reads the status and the policy; the
///   client notifies on a changed policy entry too (a raised `latest`), so a
///   dismissed banner comes back for a newer version;
/// - after attaching, and on each return to the foreground, it asks the
///   client to refetch (`refresh()`), so a cached policy the server has since
///   changed is corrected at once;
/// - while the status is `updateRequired` it re-reads the client's local
///   state every `gatePollInterval`, so an `updateUrl` that arrives with a
///   later fetch reaches the gate. It does not fetch for the gate: that would
///   defeat the client's backoff after the server refuses an outdated build.
@MainActor
final class AppUpdateModel: ObservableObject {

    @Published private(set) var status: AppVersionStatus = .unknown
    @Published private(set) var policy: ClientPlatformVersions?
    @Published private(set) var dismissedReasons: [String] = []
    @Published private(set) var appName = ""

    /// How often the gate re-reads the client's state while it shows.
    let gatePollInterval: TimeInterval

    /// Reads the status and the policy entry, without fetching.
    typealias Reader = @MainActor () async -> (AppVersionStatus, ClientPlatformVersions?)

    private let defaults: UserDefaults
    private var appId: String?
    private var read: Reader?
    private var fetch: (@MainActor () async -> Void)?
    private var statusSubscription: EventSubscription?
    private var foregroundTasks: [Task<Void, Never>] = []
    private var pollTask: Task<Void, Never>?
    /// The last read started, and the newest one applied: an older read that
    /// finishes late never overwrites a newer one.
    private var lastToken = 0
    private var appliedToken = 0

    /// - Parameters:
    ///   - defaults: Where this device's dismissals live.
    ///   - gatePollInterval: Seconds between the gate's re-reads.
    init(defaults: UserDefaults = .standard, gatePollInterval: TimeInterval = 5) {
        self.defaults = defaults
        self.gatePollInterval = gatePollInterval
    }

    // MARK: - What the views read

    /// The banner, or nil for any status but available and recommended, and
    /// when every reason it would show for has been dismissed.
    var notice: AppUpdateNotice? {
        Self.notice(status: status, policy: policy, appName: appName, dismissed: dismissedReasons)
    }

    /// The gate, set only while the status is `updateRequired`.
    var gate: AppUpdateGateState? {
        Self.gate(status: status, policy: policy, appName: appName)
    }

    /// Hide the banner on this device until a new reason appears (a raised
    /// `latest`, a raised `minRecommended`, or a move from available to
    /// recommended). Replaces what was dismissed before.
    func dismiss() {
        let reasons = Self.reasons(status: status, policy: policy)
        guard !reasons.isEmpty else { return }
        dismissedReasons = reasons
        if let appId { defaults.set(reasons, forKey: Self.dismissalKey(appId: appId)) }
    }

    // MARK: - Attaching

    /// Follow `client`'s version status for the app `appId`, whose name the
    /// wording carries. Counts as the app's first ask, so the client fetches
    /// the public policy now and on its own schedule after.
    func attach(to client: JsBaoClient, appId: String, appName: String) {
        let api = client.appVersion
        // The handler runs off the main actor: hop before touching the model.
        statusSubscription = api.onStatusChange { [weak self] _ in
            Task { @MainActor in await self?.reread() }
        }
        attach(
            appId: appId,
            appName: appName,
            read: { (await api.getStatus(), await api.getPolicy()) },
            fetch: { _ = await api.refresh() }
        )
        for name in Self.foregroundNotifications {
            foregroundTasks.append(Task { @MainActor [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name).map({ _ in () }) {
                    guard let self else { return }
                    await self.refresh()
                }
            })
        }
    }

    /// The attach path with the client's reads given as closures: the first
    /// read, then one refetch. `attach(to:appId:appName:)` calls it; tests
    /// call it with plain values.
    func attach(appId: String, appName: String, read: @escaping Reader, fetch: @escaping @MainActor () async -> Void) {
        self.appId = appId
        self.appName = appName
        self.read = read
        self.fetch = fetch
        dismissedReasons = Self.storedReasons(defaults.object(forKey: Self.dismissalKey(appId: appId)))
        Task { @MainActor [weak self] in
            await self?.reread()
            await self?.refresh()
        }
    }

    /// Ask the client to fetch the policy now (joining a fetch already
    /// running), then read the status and the policy.
    func refresh() async {
        await fetch?()
        await reread()
    }

    /// Read the status and the policy and apply them, unless a newer read
    /// was applied first.
    func reread() async {
        guard let read else { return }
        let token = nextReadToken()
        let (status, policy) = await read()
        apply(status: status, policy: policy, token: token)
    }

    /// The token of a read about to start.
    func nextReadToken() -> Int {
        lastToken += 1
        return lastToken
    }

    /// Apply a read that started with `token`; an older token than the one
    /// last applied changes nothing.
    func apply(status: AppVersionStatus, policy: ClientPlatformVersions?, token: Int) {
        guard token > appliedToken else { return }
        appliedToken = token
        apply(status: status, policy: policy)
    }

    /// The single entry point that sets `status` and `policy`.
    func apply(status: AppVersionStatus, policy: ClientPlatformVersions?) {
        if self.status != status { self.status = status }
        if self.policy != policy { self.policy = policy }
        updateGatePoll()
    }

    private func updateGatePoll() {
        guard status == .updateRequired, read != nil else {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        guard pollTask == nil else { return }
        let nanoseconds = UInt64(max(gatePollInterval, 0.01) * 1_000_000_000)
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled, let self, self.status == .updateRequired else { return }
                await self.reread()
            }
        }
    }

    // MARK: - Rules

    /// UIKit's and AppKit's return-to-foreground notifications, by name, as
    /// the client observes them, so the model imports neither framework.
    static let foregroundNotifications = [
        Notification.Name("UIApplicationDidBecomeActiveNotification"),
        Notification.Name("NSApplicationDidBecomeActiveNotification"),
    ]

    /// Where an app's dismissed reasons are kept in `UserDefaults`.
    static func dismissalKey(appId: String) -> String {
        "primitive.appUpdate.dismissed:\(appId)"
    }

    /// Why the banner shows, as the Vue template names it:
    /// `available:<latest>` or `recommended:<minRecommended>:<latest>`.
    /// Nothing for any other status.
    static func reasons(status: AppVersionStatus, policy: ClientPlatformVersions?) -> [String] {
        switch status {
        case .updateAvailable:
            return ["available:\(policy?.latest ?? "")"]
        case .updateRecommended:
            return ["recommended:\(policy?.minRecommended ?? ""):\(policy?.latest ?? "")"]
        case .current, .updateRequired, .unknown:
            return []
        }
    }

    /// A stored dismissal: a string array, or nothing dismissed.
    static func storedReasons(_ value: Any?) -> [String] {
        value as? [String] ?? []
    }

    static func notice(
        status: AppVersionStatus,
        policy: ClientPlatformVersions?,
        appName: String,
        dismissed: [String]
    ) -> AppUpdateNotice? {
        let reasons = reasons(status: status, policy: policy)
        guard !reasons.isEmpty, !reasons.allSatisfy(dismissed.contains) else { return nil }
        let kind: AppUpdateNoticeKind = status == .updateRecommended ? .recommended : .available
        return AppUpdateNotice(
            kind: kind,
            message: noticeMessage(kind: kind, appName: appName),
            updateURL: updateURL(from: policy?.updateUrl)
        )
    }

    static func gate(status: AppVersionStatus, policy: ClientPlatformVersions?, appName: String) -> AppUpdateGateState? {
        guard status == .updateRequired else { return nil }
        return AppUpdateGateState(
            title: gateTitle,
            message: gateMessage(appName: appName),
            updateURL: updateURL(from: policy?.updateUrl)
        )
    }

    static func noticeMessage(kind: AppUpdateNoticeKind, appName: String) -> String {
        switch kind {
        case .available: return "A new version of \(appName) is available."
        case .recommended: return "An update to \(appName) is recommended."
        }
    }

    static let gateTitle = "Update required"

    static func gateMessage(appName: String) -> String {
        "This version of \(appName) is no longer supported. Install the latest version to continue."
    }

    /// The policy's `updateUrl` as a URL, or nil when it is absent, blank, or
    /// not an absolute URL.
    static func updateURL(from value: String?) -> URL? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return nil }
        // A web link needs a host; an App Store `itms-apps:` link may not.
        if scheme == "http" || scheme == "https", (url.host ?? "").isEmpty { return nil }
        return url
    }
}
