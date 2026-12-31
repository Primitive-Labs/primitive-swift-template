import Foundation
import XCTest
import JsBaoClient
@testable import PrimitiveAppTemplate

/// How many times a loader's `load` ran, on the main actor.
@MainActor
final class LoadCount {
    var value = 0
}

/// The reload callback a `.custom` trigger was handed.
@MainActor
final class ReloadHook {
    var reload: (() -> Void)?
}

/// A model-subscription callback a test fires by hand.
final class ModelChange: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable () -> Void)?
    private(set) var unsubscribed = false

    func subscribe(_ callback: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        lock.withLock { self.callback = callback }
        return { [self] in lock.withLock { unsubscribed = true; self.callback = nil } }
    }

    func fire() {
        lock.withLock { callback }?()
    }
}

/// Loads that each wait until the test finishes them, in order. Each returns
/// its own number. Waiting ignores cancellation, as a read already running does.
@MainActor
final class LoadGates {
    private(set) var started = 0
    private var waiting: [(Int, CheckedContinuation<Int, Never>)] = []

    func wait() async -> Int {
        started += 1
        let n = started
        return await withCheckedContinuation { waiting.append((n, $0)) }
    }

    func finishNext() {
        guard !waiting.isEmpty else { return }
        let (n, continuation) = waiting.removeFirst()
        continuation.resume(returning: n)
    }

    func finishAll() {
        while !waiting.isEmpty { finishNext() }
    }
}

/// How many times a background writer changed the model.
final class FireCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var done = false
    var value: Int { lock.withLock { count } }
    var finished: Bool { lock.withLock { done } }
    func increment() { lock.withLock { count += 1 } }
    func finish() { lock.withLock { done = true } }
}

/// `BaoDataLoader`: its db3 triggers against the test backend, and the
/// loader rules that need no backend.
@MainActor
final class BaoDataLoaderTests: XCTestCase {
    private func counting(_ loader: BaoDataLoader<Int>, client: JsBaoClient?, triggers: [LoaderTrigger] = [.onDb3Events]) -> LoadCount {
        let count = LoadCount()
        loader.bind(client: client, subscribeTo: triggers) { _ in
            count.value += 1
            return count.value
        }
        return count
    }

    private func settle() async throws {
        try await Task.sleep(nanoseconds: 400_000_000)
    }

    // MARK: - db3 events (live)

    func testADb3BecomingReadyAndBeingEvictedEachReloadOnce() async throws {
        let app = try await TestApp.signedIn()
        let client = try XCTUnwrap(app.client)
        let info = try await TestDb3.create(in: app, title: "Loader")

        let loader = BaoDataLoader<Int>()
        let count = counting(loader, client: client)
        try await eventually("the first load") { loader.initialDataLoaded }
        XCTAssertEqual(count.value, 1)

        let subscription = try app.subscribe(db3: info.id)
        try await subscription.ready()
        try await eventually("a reload on db3:ready") { count.value == 2 }

        // Bound after the db3 is ready: no reload until the next event.
        let late = BaoDataLoader<Int>()
        let lateCount = counting(late, client: client)
        try await eventually("the late loader's first load") { late.initialDataLoaded }
        try await settle()
        XCTAssertEqual(count.value, 2, "one reload for one ready")
        XCTAssertEqual(lateCount.value, 1)

        try await client.db3.evict(info.id, options: Db3EvictOptions(force: true))
        try await eventually("a reload on db3:evicted") { count.value == 3 && lateCount.value == 2 }
        try await settle()
        XCTAssertEqual(count.value, 3)
        XCTAssertEqual(lateCount.value, 2)
        loader.unbind()
        late.unbind()
        await TestApp.tearDown(app)
    }

    func testOnConnectReloadsWhenTheConnectionComesBack() async throws {
        let app = try await TestApp.signedIn()
        let client = try XCTUnwrap(app.client)
        let loader = BaoDataLoader<Int>()
        let count = counting(loader, client: client, triggers: [.onConnect])
        try await eventually("the first load") { loader.initialDataLoaded }

        await client.setShouldConnect(false)
        try await eventually("disconnected") { !client.isConnected }
        await client.setShouldConnect(true)
        try await eventually("a reload on reconnect") { count.value >= 2 }
        loader.unbind()
        await TestApp.tearDown(app)
    }

    // MARK: - No backend

    /// A client that never connects: enough to bind to.
    private func offlineClient() -> JsBaoClient {
        JsBaoClient(options: JsBaoClientOptions(
            apiUrl: "http://127.0.0.1:9",
            wsUrl: "ws://127.0.0.1:9",
            appId: "loader-tests",
            offline: true,
            storageConfig: .memory,
            autoNetwork: false
        ))
    }

    func testTheDb3TriggerListensForReadyGoneAndEvicted() {
        XCTAssertEqual(
            LoaderTrigger.db3EventTypes.map { String(describing: $0) },
            ["Db3ReadyEvent", "Db3GoneEvent", "Db3EvictedEvent"]
        )
    }

    func testBindingANilClientDoesNothing() async throws {
        let loader = BaoDataLoader<Int>()
        let count = counting(loader, client: nil)
        try await settle()
        XCTAssertEqual(count.value, 0)
        XCTAssertNil(loader.data)
        XCTAssertFalse(loader.isLoading)
    }

    func testTheFirstLoadSkipsTheDebounceAndAModelChangeReloads() async throws {
        let client = offlineClient()
        let change = ModelChange()
        let loader = BaoDataLoader<Int>()
        loader.debounceInterval = 0.2
        let count = counting(loader, client: client, triggers: [.onModel(subscribe: change.subscribe)])
        try await eventually("the first load, at once", timeout: 0.15) { count.value == 1 }

        change.fire()
        change.fire()
        try await eventually("one debounced reload") { count.value == 2 }
        try await settle()
        XCTAssertEqual(count.value, 2, "a burst coalesces")

        loader.unbind()
        XCTAssertTrue(change.unsubscribed)
        await client.destroy()
    }

    func testAChangeWhilePausedReloadsOnceWhenThePauseEnds() async throws {
        let client = offlineClient()
        let change = ModelChange()
        let loader = BaoDataLoader<Int>()
        loader.debounceInterval = 0.01
        let count = counting(loader, client: client, triggers: [.onModel(subscribe: change.subscribe)])
        try await eventually("the first load") { count.value == 1 }

        // Nothing changed while paused: resuming loads nothing.
        loader.isPaused = true
        loader.isPaused = false
        try await settle()
        XCTAssertEqual(count.value, 1)

        loader.isPaused = true
        change.fire()
        change.fire()
        try await settle()
        XCTAssertEqual(count.value, 1, "nothing loads while paused")

        loader.isPaused = false
        try await eventually("a reload when the pause ends") { count.value == 2 }
        try await settle()
        XCTAssertEqual(count.value, 2, "exactly one reload")
        XCTAssertEqual(loader.data, 2)
        loader.unbind()
        await client.destroy()
    }

    func testALoaderBoundWhilePausedLoadsWhenThePauseEnds() async throws {
        let client = offlineClient()
        let loader = BaoDataLoader<Int>()
        loader.isPaused = true
        let count = counting(loader, client: client, triggers: [])
        try await settle()
        XCTAssertEqual(count.value, 0)

        loader.isPaused = false
        try await eventually("the first load after the pause") { count.value == 1 }
        loader.unbind()
        await client.destroy()
    }

    // MARK: - A busy model

    /// Bind a loader whose every load takes `seconds` and returns its own
    /// number. The sleep ignores cancellation, as a read that is already
    /// running does.
    private func slowCounting(
        _ loader: BaoDataLoader<Int>,
        client: JsBaoClient,
        change: ModelChange,
        seconds: Double
    ) -> LoadCount {
        let count = LoadCount()
        loader.bind(client: client, subscribeTo: [.onModel(subscribe: change.subscribe)]) { _ in
            count.value += 1
            let n = count.value
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return n
        }
        return count
    }

    func testAChangeDuringALoadLetsItLandThenReloadsOnce() async throws {
        let client = offlineClient()
        let change = ModelChange()
        let loader = BaoDataLoader<Int>()
        loader.debounceInterval = 0.01
        let gates = LoadGates()
        loader.bind(client: client, subscribeTo: [.onModel(subscribe: change.subscribe)]) { _ in
            await gates.wait()
        }
        try await eventually("the first load starts") { gates.started == 1 }

        for _ in 0..<5 {
            change.fire()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await settle()
        XCTAssertEqual(gates.started, 1, "no second load starts while the first is running")

        gates.finishNext()
        try await eventually("the running load lands") { loader.data == 1 }
        XCTAssertTrue(loader.initialDataLoaded)
        try await eventually("one more load for the changes made during it") { gates.started == 2 }

        gates.finishNext()
        try await eventually("the second load lands") { loader.data == 2 }
        XCTAssertFalse(loader.isLoading)
        try await settle()
        XCTAssertEqual(gates.started, 2, "exactly one more load")
        loader.unbind()
        gates.finishAll()
        await client.destroy()
    }

    func testAFailedLoadStillRunsTheOneReloadItOwes() async throws {
        let client = offlineClient()
        let change = ModelChange()
        let loader = BaoDataLoader<Int>()
        loader.debounceInterval = 0.01
        let gates = LoadGates()
        loader.bind(client: client, subscribeTo: [.onModel(subscribe: change.subscribe)]) { _ in
            let n = await gates.wait()
            if n == 1 { throw TimedOut(what: "the first load") }
            return n
        }
        // Held open until both changes have reached the loader.
        try await eventually("the first load starts") { gates.started == 1 }
        change.fire()
        change.fire()
        try await settle()
        XCTAssertEqual(gates.started, 1)
        gates.finishNext()

        try await eventually("the reload after the failed load") { gates.started == 2 }
        gates.finishNext()
        try await eventually("the reload's data") { loader.data == 2 }
        XCTAssertNil(loader.error)
        try await settle()
        XCTAssertEqual(gates.started, 2)
        loader.unbind()
        await client.destroy()
    }

    func testABusyModelShowsRowsAboutOncePerLoad() async throws {
        let client = offlineClient()
        let change = ModelChange()
        let loader = BaoDataLoader<Int>()
        loader.debounceInterval = 0.02
        let load = 0.3
        let count = slowCounting(loader, client: client, change: change, seconds: load)

        // The model changes 50 times, 50ms apart (at least 2.5s), several
        // changes per load, from a thread of its own as a sync or an import
        // writing rows does. A fixed count, not a deadline: on a loaded machine
        // the sleeps overshoot, and a deadline would cut the changes short.
        let fires = FireCount()
        let writer = Thread {
            for _ in 0..<50 {
                change.fire()
                fires.increment()
                Thread.sleep(forTimeInterval: 0.05)
            }
            fires.finish()
        }
        let started = Date()
        writer.start()
        var firstLanded: TimeInterval?
        var seen: [Int] = []
        while !fires.finished {
            try await Task.sleep(nanoseconds: 5_000_000)
            if let data = loader.data, seen.last != data {
                seen.append(data)
                if firstLanded == nil { firstLanded = Date().timeIntervalSince(started) }
            }
        }
        XCTAssertGreaterThanOrEqual(fires.value, 15, "the model kept changing")
        let landed = try XCTUnwrap(firstLanded, "rows land while the changes continue")
        XCTAssertLessThan(landed, load * 4, "the first rows land about one load after it starts")
        XCTAssertGreaterThanOrEqual(seen.count, 4, "rows refresh about once per load: \(seen)")

        // The writer's last change can still be on its way (a main-actor hop,
        // then the debounce), so the loader may look idle just before that
        // change's load starts. Read the count only once a window longer than
        // one load has passed with no load running and none starting.
        let atStop = count.value
        try await waitUntilQuiet(loader, count: count, for: load + 0.2)
        let after = count.value
        XCTAssertEqual(loader.data, after, "the last load's rows are shown")
        XCTAssertLessThanOrEqual(
            after - atStop, 2,
            "once the changes stop, only a load for a change still on its way and the one rerun it owes start"
        )
        try await settle()
        XCTAssertEqual(count.value, after, "no load starts once the loader is quiet")
        loader.unbind()
        await client.destroy()
    }

    /// Wait until `loader` has run no load, and started none, for `window`
    /// seconds on end. A load that runs or starts restarts the window.
    ///
    /// The window starts at the first poll that sees the loader idle, never
    /// while it loads: a poll delayed past `window` while a load runs would
    /// otherwise count that load's time as quiet and return the moment it ends.
    private func waitUntilQuiet(
        _ loader: BaoDataLoader<Int>,
        count: LoadCount,
        for window: TimeInterval,
        timeout: TimeInterval = 15
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var seen = count.value
        var quietSince: Date?
        while true {
            if loader.isLoading {
                quietSince = nil
            } else if quietSince == nil || count.value != seen {
                seen = count.value
                quietSince = Date()
            } else if let since = quietSince, Date().timeIntervalSince(since) >= window {
                return
            }
            guard Date() < deadline else {
                throw TimedOut(what: "the loader to stay quiet for \(window)s")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testReadyGoingFalseDiscardsTheLoadInFlight() async throws {
        let client = offlineClient()
        let loader = BaoDataLoader<Int>()
        let gates = LoadGates()
        loader.bind(client: client, subscribeTo: []) { _ in await gates.wait() }
        try await eventually("loading") { gates.started == 1 }
        XCTAssertTrue(loader.isLoading)

        loader.ready = false
        XCTAssertFalse(loader.isLoading)
        gates.finishNext()
        try await settle()
        XCTAssertNil(loader.data, "the load in flight lands nothing")
        XCTAssertFalse(loader.initialDataLoaded)
        XCTAssertNil(loader.error)
        loader.unbind()
        await client.destroy()
    }

    func testBindingAgainReplacesTheSubscriptions() async throws {
        let client = offlineClient()
        let installs = LoadCount()
        let cancels = LoadCount()
        let hook = ReloadHook()
        let trigger = LoaderTrigger.custom { _, reload in
            installs.value += 1
            hook.reload = reload
            return EventSubscription { MainActor.assumeIsolated { cancels.value += 1 } }
        }
        let loader = BaoDataLoader<Int>()
        _ = counting(loader, client: client, triggers: [trigger])
        XCTAssertEqual(cancels.value, 0)
        let second = counting(loader, client: client, triggers: [trigger])
        XCTAssertEqual(cancels.value, 1, "the first binding's subscription is cancelled")
        XCTAssertEqual(installs.value, 2)
        try await eventually("the second binding loaded") { second.value == 1 }

        hook.reload?()
        try await eventually("a custom reload") { second.value == 2 }
        loader.unbind()
        XCTAssertEqual(cancels.value, 2)
        await client.destroy()
    }

    func testALoadThatResolvesAfterUnbindOrClearPublishesNothing() async throws {
        let client = offlineClient()
        for end in ["unbind", "clear"] {
            let loader = BaoDataLoader<Int>()
            let gates = LoadGates()
            loader.bind(client: client, subscribeTo: []) { _ in await gates.wait() }
            try await eventually("loading") { gates.started == 1 }
            XCTAssertTrue(loader.isLoading, end)
            if end == "unbind" { loader.unbind() } else { loader.clear() }
            gates.finishNext()
            try await settle()
            XCTAssertNil(loader.data, end)
            XCTAssertFalse(loader.initialDataLoaded, end)
        }
        await client.destroy()
    }
}
