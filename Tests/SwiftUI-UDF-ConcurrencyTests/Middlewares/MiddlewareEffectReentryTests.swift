import Combine
@testable import UDF
import UDFSwiftTesting
import Testing
import Foundation
import os

/// Regression tests for https://github.com/Maks-Jago/SwiftUI-UDF/issues/176.
///
/// A middleware releases the cancellation id of an effect before the store reduces the effect's result
/// (or `Actions.DidCancelEffect`). An `observe(state:)` call triggered in that window by another change in the
/// middleware's scope still sees the flow in `.loading`, finds no running effect and starts the effect again.
///
/// The re-entry tests (`concurrencyEffectsRunOncePerStart`, `combineEffectsRunOncePerStart`) capture the bug, and
/// `staleCompletionDoesNotReleaseNewerEffect` captures a completion of a cancelled effect that frees the id of the
/// effect started after it. The guards (`cancelAndRestartInOneReductionStartsNewEffect`,
/// `pollingEffectRunsOncePerTick`, `restartAfterCompletionRunsEffectAgain`,
/// `immediateEffectDoesNotLeaveStaleCancellation`) pin the behaviour a fix must keep.
@Suite struct MiddlewareEffectReentryTests {
    // MARK: - Re-entry before the result is reduced

    @Test("Two concurrency effects started by one action each run once")
    func concurrencyEffectsRunOncePerStart() async {
        let store = await TestStore(initial: AppState())
        await store.subscribe(ConcurrencyFlowsMiddleware.self)

        await store.dispatch(Actions.StartBothFlows())
        await store.wait()

        #expect(await store.state.runs.flowAResults == 1, "Effect A must run once for one start")
        #expect(await store.state.runs.flowBResults == 1, "Effect B must run once for one start")
        #expect(await store.state.flowA == .done)
        #expect(await store.state.flowB == .done)
    }

    @Test("Two Combine effects started by one action each run once")
    func combineEffectsRunOncePerStart() async {
        let store = await TestStore(initial: AppState())
        await store.subscribe(CombineFlowsMiddleware.self)

        await store.dispatch(Actions.StartBothFlows())
        await store.wait()

        #expect(await store.state.runs.flowAResults == 1, "Effect A must run once for one start")
        #expect(await store.state.runs.flowBResults == 1, "Effect B must run once for one start")
        #expect(await store.state.flowA == .done)
        #expect(await store.state.flowB == .done)
    }

    @Test("A cancelled effect that finishes late does not release the effect started after it")
    func staleCompletionDoesNotReleaseNewerEffect() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(GatedEffectMiddleware.self, environment: probe)

        await store.dispatch(Actions.RunGatedEffect())
        var success = await waitForCondition { probe.effectStarts == 1 }
        #expect(success, "Effect 1 should start")

        // Effect 1 ignores cancellation until its gate opens, so it is still running after `cancel(by:)`.
        await store.dispatch(Actions.CancelGatedEffect())
        success = await waitForCondition { probe.cancelCalls == 1 }
        #expect(success, "The middleware should cancel effect 1")

        await store.dispatch(Actions.RunGatedEffect())
        success = await waitForCondition { probe.effectStarts == 2 }
        #expect(success, "Effect 2 should start once effect 1 is cancelled")

        // Effect 1 finishes while effect 2 is still running under the same cancellation id.
        probe.openGate(1)
        success = await waitForCondition { await store.state.runs.gatedCancellations == 1 }
        #expect(success, "Effect 1 should end with DidCancelEffect")

        await store.dispatch(Actions.RunGatedEffect())
        success = await waitForCondition { probe.runRequests == 3 }
        #expect(success, "The middleware should handle the third run request")

        probe.openGate(2)
        await store.wait()

        #expect(probe.effectStarts == 2, "A run request while effect 2 is running must be dropped")
        #expect(await store.state.runs.gatedResults == 1, "Only effect 2 must deliver its result")
    }

    // MARK: - Guards a fix must keep

    @Test("Cancelling and restarting a flow in one reduction starts the new effect")
    func cancelAndRestartInOneReductionStartsNewEffect() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(RestartableSearchMiddleware.self, environment: probe)

        await store.dispatch(Actions.Search(query: RestartableSearchMiddleware.slowQuery))
        let success = await waitForCondition { probe.effectStarts == 1 }
        #expect(success, "The first search effect should start")

        // `reduce` cancels the running effect and `observe` of the same reduction starts the new one.
        await store.dispatch(Actions.Search(query: "second"))
        await store.wait()

        #expect(probe.effectStarts == 2, "The restarted search must start a new effect")
        #expect(await store.state.search == .done(query: "second"), "The final state must come from the second effect")
        #expect(await store.state.runs.searchResults == 1, "Only the second effect must deliver its result")
    }

    @Test("A polling flow that re-enters loading from its own result runs the effect once per tick")
    func pollingEffectRunsOncePerTick() async {
        let store = await TestStore(initial: AppState())
        await store.subscribe(PollingMiddleware.self)

        await store.dispatch(Actions.StartPolling())
        let success = await waitForCondition { await store.state.polling == .done }
        await store.wait()

        #expect(success, "Polling should finish after three ticks")
        #expect(await store.state.runs.pollingTicks == 3, "The polling effect must run exactly three times")
    }

    @Test("Starting a flow again after it is done runs the effect again")
    func restartAfterCompletionRunsEffectAgain() async {
        let store = await TestStore(initial: AppState())
        await store.subscribe(ConcurrencyFlowsMiddleware.self)

        await store.dispatch(Actions.StartFlowA())
        await store.wait()
        #expect(await store.state.flowA == .done)
        #expect(await store.state.runs.flowAResults == 1, "The first start must run effect A once")

        await store.dispatch(Actions.StartFlowA())
        await store.wait()
        #expect(await store.state.flowA == .done)
        #expect(await store.state.runs.flowAResults == 2, "The second start must run effect A once more")
    }

    @Test("An effect that returns at once leaves no cancellation behind (B-03)")
    func immediateEffectDoesNotLeaveStaleCancellation() async throws {
        let store = await TestStore(initial: AppState())
        let subscribed = OSAllocatedUnfairLock<ImmediateFlowMiddleware?>(initialState: nil)
        await store.subscribe(buildMiddlewares: { store in
            let middleware = ImmediateFlowMiddleware(store: store, environment: ())
            subscribed.withLock { $0 = middleware }
            return [middleware]
        })
        let middleware = try #require(subscribed.withLock { $0 })

        // The race is narrow, so it gets many start-done cycles; the first stale cancellation ends the loop.
        let cycles = 100
        for _ in 0..<cycles {
            await store.dispatch(Actions.StartFlowA())
            await store.wait()

            guard await store.state.flowA == .done else {
                break
            }

            // The task removes its cancellation just after it queues the result, so `store.wait()` may return
            // a moment before the removal; only a cancellation that never goes away is stale.
            guard await waitForCondition(timeout: 1, condition: { middleware.cancellations.isEmpty }) else {
                break
            }
        }

        #expect(middleware.cancellations.isEmpty, "A finished effect must not leave its cancellation registered")
        #expect(await store.state.runs.flowAResults == cycles, "Every start must run the immediate effect")
        #expect(await store.state.flowA == .done, "Flow A must not stay in .loading after a start")
    }
}

// MARK: - State

extension MiddlewareEffectReentryTests {
    struct AppState: AppReducer {
        var flowA = FlowA()
        var flowB = FlowB()
        var polling = PollingFlow()
        var search = SearchFlow()
        var runs = RunsForm()
    }

    enum FlowA: IdentifiableFlow {
        case none, loading, done

        init() { self = .none }

        mutating func reduce(_ action: some Action) {
            switch action {
            case is Actions.StartFlowA, is Actions.StartBothFlows:
                self = .loading

            case is Actions.FlowADone:
                self = .done

            default:
                break
            }
        }
    }

    enum FlowB: IdentifiableFlow {
        case none, loading, done

        init() { self = .none }

        mutating func reduce(_ action: some Action) {
            switch action {
            case is Actions.StartBothFlows:
                self = .loading

            case is Actions.FlowBDone:
                self = .done

            default:
                break
            }
        }
    }

    /// The tick count is part of the flow, so each tick changes the middleware's scope and calls `observe(state:)`.
    enum PollingFlow: IdentifiableFlow {
        case none, loading(completedTicks: Int), done

        init() { self = .none }

        mutating func reduce(_ action: some Action) {
            switch action {
            case is Actions.StartPolling:
                self = .loading(completedTicks: 0)

            case is Actions.PollingTick:
                if case let .loading(completedTicks) = self {
                    let ticks = completedTicks + 1
                    self = ticks < 3 ? .loading(completedTicks: ticks) : .done
                }

            default:
                break
            }
        }
    }

    /// A search-like flow: a new query restarts it, and `Actions.DidCancelEffect` of the replaced search is ignored.
    enum SearchFlow: IdentifiableFlow {
        case none, loading(query: String), done(query: String)

        init() { self = .none }

        mutating func reduce(_ action: some Action) {
            switch action {
            case let action as Actions.Search:
                self = .loading(query: action.query)

            case let action as Actions.SearchDone:
                self = .done(query: action.query)

            default:
                break
            }
        }
    }

    /// Counts the result actions reduced; every effect run dispatches exactly one result.
    struct RunsForm: Form {
        var flowAResults = 0
        var flowBResults = 0
        var pollingTicks = 0
        var searchResults = 0
        var gatedResults = 0
        var gatedCancellations = 0

        mutating func reduce(_ action: some Action) {
            switch action {
            case is Actions.FlowADone:
                flowAResults += 1

            case is Actions.FlowBDone:
                flowBResults += 1

            case is Actions.PollingTick:
                pollingTicks += 1

            case is Actions.SearchDone:
                searchResults += 1

            case is Actions.GatedEffectDone:
                gatedResults += 1

            case let action as Actions.DidCancelEffect where action.cancellation == Cancellation.gated:
                gatedCancellations += 1

            default:
                break
            }
        }
    }

    enum Cancellation: Hashable, Sendable {
        case flowA, flowB, polling, search, gated
    }
}

private extension Actions {
    struct StartFlowA: Action {}
    struct StartBothFlows: Action {}
    struct FlowADone: Action {}
    struct FlowBDone: Action {}
    struct StartPolling: Action {}
    struct PollingTick: Action {}
    struct Search: Action { let query: String }
    struct SearchDone: Action { let query: String }
    struct RunGatedEffect: Action {}
    struct CancelGatedEffect: Action {}
    struct GatedEffectDone: Action {}
}

// MARK: - Middlewares

private extension MiddlewareEffectReentryTests {
    final class ConcurrencyFlowsMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: Void!

        func scope(for state: AppState) -> Scope {
            state.flowA
            state.flowB
        }

        func observe(state: AppState) {
            if state.flowA == .loading {
                execute(flowId: FlowA.id, cancellation: Cancellation.flowA) { _ in
                    await Task.yield()
                    return Actions.FlowADone()
                }
            }

            if state.flowB == .loading {
                execute(flowId: FlowB.id, cancellation: Cancellation.flowB) { _ in
                    await Task.yield()
                    return Actions.FlowBDone()
                }
            }
        }
    }

    final class CombineFlowsMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: Void!

        func scope(for state: AppState) -> Scope {
            state.flowA
            state.flowB
        }

        func observe(state: AppState) {
            if state.flowA == .loading {
                execute(Effect(action: Actions.FlowADone()), cancellation: Cancellation.flowA)
            }

            if state.flowB == .loading {
                execute(Effect(action: Actions.FlowBDone()), cancellation: Cancellation.flowB)
            }
        }
    }

    /// Restarts the search the usual way: `reduce` cancels the running effect for a new query, and `observe` starts
    /// the effect for the query the flow is loading.
    final class RestartableSearchMiddleware: Middleware<AppState>, @unchecked Sendable {
        static let slowQuery = "slow"

        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func scope(for state: AppState) -> Scope {
            state.search
        }

        func reduce(_ action: some Action, for state: AppState) {
            if action is Actions.Search {
                cancel(by: Cancellation.search)
            }
        }

        func observe(state: AppState) {
            guard case let .loading(query) = state.search else {
                return
            }

            execute(flowId: SearchFlow.id, cancellation: Cancellation.search) { [environment] _ in
                environment!.recordEffectStart()
                if query == Self.slowQuery {
                    // Stays in flight until the next search cancels it.
                    try await Task.sleep(nanoseconds: 10 * NSEC_PER_SEC)
                }
                return Actions.SearchDone(query: query)
            }
        }
    }

    /// Starts and cancels a gated effect on request. The first two effects wait for their gates and ignore
    /// cancellation meanwhile; any later effect returns at once.
    final class GatedEffectMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func reduce(_ action: some Action, for state: AppState) {
            switch action {
            case is Actions.RunGatedEffect:
                execute(flowId: AnyHashable(Cancellation.gated), cancellation: Cancellation.gated) { [environment] _ in
                    let probe = environment!
                    let start = probe.recordEffectStart()
                    if start <= 2 {
                        await probe.waitForGate(start)
                    }
                    return Actions.GatedEffectDone()
                }
                environment.recordRunRequest()

            case is Actions.CancelGatedEffect:
                if cancel(by: Cancellation.gated) {
                    environment.recordCancel()
                }

            default:
                break
            }
        }
    }

    final class PollingMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: Void!

        func scope(for state: AppState) -> Scope {
            state.polling
        }

        func observe(state: AppState) {
            if case .loading = state.polling {
                execute(flowId: PollingFlow.id, cancellation: Cancellation.polling) { _ in
                    await Task.yield()
                    return Actions.PollingTick()
                }
            }
        }
    }

    final class ImmediateFlowMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: Void!

        func scope(for state: AppState) -> Scope {
            state.flowA
        }

        func observe(state: AppState) {
            if state.flowA == .loading {
                // No suspension point: the task may finish before `execute` registers its cancellation.
                execute(flowId: FlowA.id, cancellation: Cancellation.flowA) { _ in
                    Actions.FlowADone()
                }
            }
        }
    }
}

// MARK: - Probe

extension MiddlewareEffectReentryTests {
    /// Records what the effects and their middlewares did, and holds an effect until the test opens its gate.
    /// A gate wait ignores task cancellation on purpose: the effect keeps running after `cancel(by:)` until the test
    /// opens its gate.
    final class EffectProbe: Sendable {
        private struct Records {
            var effectStarts = 0
            var cancelCalls = 0
            var runRequests = 0
            var openGates: Set<Int> = []
            var gateWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
        }

        private let records = OSAllocatedUnfairLock(initialState: Records())

        var effectStarts: Int { records.withLock { $0.effectStarts } }
        var cancelCalls: Int { records.withLock { $0.cancelCalls } }
        var runRequests: Int { records.withLock { $0.runRequests } }

        /// Records an effect start and returns its number, counted from 1.
        @discardableResult
        func recordEffectStart() -> Int {
            records.withLock { records in
                records.effectStarts += 1
                return records.effectStarts
            }
        }

        func recordCancel() { records.withLock { $0.cancelCalls += 1 } }
        func recordRunRequest() { records.withLock { $0.runRequests += 1 } }

        func waitForGate(_ gate: Int) async {
            await withCheckedContinuation { continuation in
                let isOpen = records.withLock { records in
                    let isOpen = records.openGates.contains(gate)
                    if !isOpen {
                        records.gateWaiters[gate, default: []].append(continuation)
                    }
                    return isOpen
                }
                if isOpen {
                    continuation.resume()
                }
            }
        }

        func openGate(_ gate: Int) {
            let waiters = records.withLock { records in
                records.openGates.insert(gate)
                return records.gateWaiters.removeValue(forKey: gate) ?? []
            }
            waiters.forEach { $0.resume() }
        }
    }
}
