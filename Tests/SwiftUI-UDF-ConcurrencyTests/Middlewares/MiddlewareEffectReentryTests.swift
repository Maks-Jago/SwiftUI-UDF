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
/// The re-entry tests (`concurrencyEffectsRunOncePerStart`, `combineEffectsRunOncePerStart`,
/// `cancelledEffectIsNotRestartedBeforeDidCancelIsReduced`) capture the bug. The guards
/// (`pollingEffectRunsOncePerTick`, `restartAfterCompletionRunsEffectAgain`,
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

    @Test("A cancelled effect is not started again while its flow waits for DidCancelEffect")
    func cancelledEffectIsNotRestartedBeforeDidCancelIsReduced() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(CancellableFlowMiddleware.self, environment: probe)

        await store.dispatch(Actions.StartFlowA())
        var success = await waitForCondition { probe.effectStarts == 1 }
        #expect(success, "Effect A should start")

        // The effect ignores cancellation until the gate opens, so `Actions.DidCancelEffect` cannot be dispatched
        // before the test opens it: flow A stays `.loading` for the rest of this window.
        await store.dispatch(Actions.CancelFlowA())
        success = await waitForCondition { probe.cancelCalls == 1 }
        #expect(success, "The middleware should cancel effect A")

        // Another change in the middleware's scope while flow A is still `.loading`.
        await store.dispatch(Actions.TouchControl())
        success = await waitForCondition { probe.touchObserved }
        #expect(success, "The middleware should observe the touched control flow")
        #expect(await store.state.flowA == .loading, "DidCancelEffect must not be reduced yet")

        probe.openGate()
        await store.wait()

        #expect(probe.effectStarts == 1, "A cancelled effect must not be started again by an unrelated observe")
        #expect(await store.state.flowA == .cancelled, "DidCancelEffect should move flow A out of .loading")
    }

    // MARK: - Guards a fix must keep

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
        var control = ControlFlow()
        var polling = PollingFlow()
        var runs = RunsForm()
    }

    enum FlowA: IdentifiableFlow {
        case none, loading, done, cancelled

        init() { self = .none }

        mutating func reduce(_ action: some Action) {
            switch action {
            case is Actions.StartFlowA, is Actions.StartBothFlows:
                self = .loading

            case is Actions.FlowADone:
                self = .done

            case let action as Actions.DidCancelEffect where action.cancellation == Cancellation.flowA:
                self = .cancelled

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

    enum ControlFlow: IdentifiableFlow {
        case none, cancelRequested, touched

        init() { self = .none }

        mutating func reduce(_ action: some Action) {
            switch action {
            case is Actions.CancelFlowA:
                self = .cancelRequested

            case is Actions.TouchControl:
                self = .touched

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

    /// Counts the result actions reduced; every effect run dispatches exactly one result.
    struct RunsForm: Form {
        var flowAResults = 0
        var flowBResults = 0
        var pollingTicks = 0

        mutating func reduce(_ action: some Action) {
            switch action {
            case is Actions.FlowADone:
                flowAResults += 1

            case is Actions.FlowBDone:
                flowBResults += 1

            case is Actions.PollingTick:
                pollingTicks += 1

            default:
                break
            }
        }
    }

    enum Cancellation: Hashable, Sendable {
        case flowA, flowB, polling
    }
}

private extension Actions {
    struct StartFlowA: Action {}
    struct StartBothFlows: Action {}
    struct FlowADone: Action {}
    struct FlowBDone: Action {}
    struct CancelFlowA: Action {}
    struct TouchControl: Action {}
    struct StartPolling: Action {}
    struct PollingTick: Action {}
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

    final class CancellableFlowMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func scope(for state: AppState) -> Scope {
            state.flowA
            state.control
        }

        func observe(state: AppState) {
            if state.flowA == .loading {
                execute(flowId: FlowA.id, cancellation: Cancellation.flowA) { [environment] _ in
                    let probe = environment!
                    probe.recordEffectStart()
                    await probe.waitForGate()
                    try Task.checkCancellation()
                    return Actions.FlowADone()
                }
            }

            if state.control == .cancelRequested, cancel(by: Cancellation.flowA) {
                environment.recordCancel()
            }

            if state.control == .touched {
                environment.recordTouchObserved()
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
    /// Records what the cancellable effect and its middleware did, and holds the effect until the test opens the gate.
    /// The gate wait ignores task cancellation on purpose: it keeps `Actions.DidCancelEffect` from being dispatched
    /// until the test has checked the window between `cancel(by:)` and the reduce of that action.
    final class EffectProbe: Sendable {
        private struct Records {
            var effectStarts = 0
            var cancelCalls = 0
            var touchObserved = false
            var isGateOpen = false
            var gateWaiters: [CheckedContinuation<Void, Never>] = []
        }

        private let records = OSAllocatedUnfairLock(initialState: Records())

        var effectStarts: Int { records.withLock { $0.effectStarts } }
        var cancelCalls: Int { records.withLock { $0.cancelCalls } }
        var touchObserved: Bool { records.withLock { $0.touchObserved } }

        func recordEffectStart() { records.withLock { $0.effectStarts += 1 } }
        func recordCancel() { records.withLock { $0.cancelCalls += 1 } }
        func recordTouchObserved() { records.withLock { $0.touchObserved = true } }

        func waitForGate() async {
            await withCheckedContinuation { continuation in
                let isOpen = records.withLock { records in
                    if !records.isGateOpen {
                        records.gateWaiters.append(continuation)
                    }
                    return records.isGateOpen
                }
                if isOpen {
                    continuation.resume()
                }
            }
        }

        func openGate() {
            let waiters = records.withLock { records in
                records.isGateOpen = true
                defer { records.gateWaiters.removeAll() }
                return records.gateWaiters
            }
            waiters.forEach { $0.resume() }
        }
    }
}
