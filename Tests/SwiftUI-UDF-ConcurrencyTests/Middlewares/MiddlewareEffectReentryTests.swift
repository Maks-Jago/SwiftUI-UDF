import Combine
@testable import UDF
import UDFSwiftTesting
import Testing
import Foundation
import os

/// Regression tests for https://github.com/Maks-Jago/SwiftUI-UDF/issues/176.
///
/// Before the fix, a middleware released the cancellation id of an effect before the store reduced the effect's
/// result. An `observe(state:)` call triggered in that window by another change in the middleware's scope still saw
/// the flow in `.loading`, found no running effect and started the effect again. The id is now released once the
/// result is reduced, and every registration carries a token, so a late completion releases only its own.
///
/// The re-entry tests (`concurrencyEffectsRunOncePerStart`, `combineEffectsRunOncePerStart`) and
/// `staleCompletionDoesNotReleaseNewerEffect` cover those cases. The guards (`cancelAndRestartInOneReductionStartsNewEffect`,
/// `pollingEffectRunsOncePerTick`, `combinePollingEffectRunsOncePerTick`, `restartAfterCompletionRunsEffectAgain`,
/// `immediateEffectDoesNotLeaveStaleCancellation`, `runStreamKeepsIdUntilCompletedAndReduced`,
/// `resultWithImmediatePartReleasesWithIt`, `delayedOnlyResultReleasesWithFirstReducedPart`,
/// `equalDelaysReleaseIdWithFirstReducedPart`, `equalDelaysOfOneValueKeepIdForNextValue`, `emptyResultReleasesId`,
/// `animatedPollingEffectRunsOncePerTick`, `combineAnimatedPollingEffectRunsOncePerTick`,
/// `cancelledEffectThrowingAnotherErrorLeavesTestGroup`) pin the behaviour around it.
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

    @Test("An effect that returns at once leaves no cancellation behind")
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

            // `store.wait()` covers the release of the cancellation, so a cancellation left here is stale.
            guard await waitForCondition(timeout: 1, condition: { middleware.cancellations.isEmpty }) else {
                break
            }
        }

        #expect(middleware.cancellations.isEmpty, "A finished effect must not leave its cancellation registered")
        #expect(await store.state.runs.flowAResults == cycles, "Every start must run the immediate effect")
        #expect(await store.state.flowA == .done, "Flow A must not stay in .loading after a start")
    }

    @Test("A Combine polling flow that re-enters loading from its own result runs the effect once per tick")
    func combinePollingEffectRunsOncePerTick() async {
        let store = await TestStore(initial: AppState())
        await store.subscribe(CombinePollingMiddleware.self)

        await store.dispatch(Actions.StartPolling())
        let success = await waitForCondition { await store.state.polling == .done }
        await store.wait()

        #expect(success, "Polling should finish after three ticks")
        #expect(await store.state.runs.pollingTicks == 3, "The polling effect must run exactly three times")
    }

    @Test("A run stream keeps its id until it has completed and its last value is reduced")
    func runStreamKeepsIdUntilCompletedAndReduced() async throws {
        let probe = StreamProbe()
        let store = await TestStore(initial: AppState())
        let subscribed = OSAllocatedUnfairLock<StreamMiddleware?>(initialState: nil)
        await store.subscribe(buildMiddlewares: { store in
            let middleware = StreamMiddleware(store: store, environment: probe)
            subscribed.withLock { $0 = middleware }
            return [middleware]
        })
        let middleware = try #require(subscribed.withLock { $0 })

        await store.dispatch(Actions.StartStream())
        var success = await waitForCondition { probe.subscriptions == 1 }
        #expect(success, "The stream should be subscribed")

        probe.send(Actions.StreamValue())
        probe.send(Actions.StreamValue())
        success = await waitForCondition { await store.state.runs.streamValues == 2 }
        #expect(success, "Both values should be reduced")
        await store.wait()
        #expect(middleware.cancellations[Cancellation.stream] != nil, "A stream that has not completed keeps its id")

        // A second start while the stream is open must be dropped. `Ping` is handled on the middleware's queue after
        // any subscription the second start could have queued.
        await store.dispatch(Actions.StartStream())
        await store.dispatch(Actions.Ping())
        success = await waitForCondition { probe.pings == 1 }
        #expect(success, "The middleware should handle the ping")
        #expect(probe.subscriptions == 1, "A start while the stream keeps its id must be dropped")

        probe.send(Actions.StreamValue())
        probe.finish()
        success = await waitForCondition { await store.state.runs.streamValues == 3 }
        #expect(success, "The last value should be reduced")
        success = await waitForCondition { middleware.cancellations.isEmpty }
        #expect(success, "The id should be released once the stream has completed and its last value is reduced")

        await store.dispatch(Actions.StartStream())
        await store.dispatch(Actions.Ping())
        success = await waitForCondition { probe.pings == 2 }
        #expect(success, "The middleware should handle the second ping")
        #expect(probe.subscriptions == 2, "A start after the release must be accepted")
    }

    @Test("A result with an immediate and a delayed part frees the id once the immediate part is reduced")
    func resultWithImmediatePartReleasesWithIt() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(DelayedResultMiddleware.self, environment: probe)

        // The middleware starts the effect again from the reduce of the immediate part, a second before the delayed
        // part lands.
        await store.dispatch(Actions.StartMixedResult())
        var success = await waitForCondition { probe.effectStarts == 2 }
        #expect(success, "A start from the reduce of the immediate part must run the effect")

        // Wait for the delayed parts without blocking a thread for the whole delay, then for the rest.
        success = await waitForCondition { await store.state.runs.mixedDelayed == 2 }
        await store.wait()

        #expect(success, "Both delayed parts should be reduced")
        #expect(probe.idTaken(at: .immediatePart) == false, "The id must be free once the immediate part is reduced")
        #expect(await store.state.runs.mixedImmediate == 2)
    }

    @Test("A result made only of delayed parts frees the id once the first of them is reduced")
    func delayedOnlyResultReleasesWithFirstReducedPart() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(DelayedResultMiddleware.self, environment: probe)

        await store.dispatch(Actions.StartDelayedOnlyResult())
        var success = await waitForCondition { probe.effectStarts >= 1 }
        #expect(success, "The effect should start")

        // The middleware reads the id and the state in one block. If the shorter part is not reduced yet, the id must be
        // taken; if this test ran late and the part is reduced already, the check says nothing, because the restart
        // from that part has taken the id again.
        await store.dispatch(Actions.CheckDelayedId())

        // The middleware starts the effect again from the reduce of the shorter part.
        success = await waitForCondition { probe.effectStarts == 2 }
        #expect(success, "A start from the reduce of the shorter part must run the effect")

        // Wait for the longer parts without blocking a thread for the whole delay, then for the rest.
        success = await waitForCondition { await store.state.runs.longDelayed == 2 }
        await store.wait()
        #expect(success, "Both longer parts should be reduced")

        if let idTaken = probe.idTaken(at: .beforeShortPart) {
            #expect(idTaken, "The id must stay taken until the shorter part is reduced")
        }
        #expect(probe.idTaken(at: .shortPart) == false, "The id must be free once the shorter part is reduced")
        #expect(await store.state.runs.shortDelayed == 2)
    }

    @Test("Parts with equal delays free the id with whichever is reduced first", arguments: EffectKind.allCases)
    func equalDelaysReleaseIdWithFirstReducedPart(kind: EffectKind) async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(EqualDelaysMiddleware.self, environment: probe)

        // Equal delays end in any order, so one round could pass by luck. The middleware starts each next round from
        // the reduce of the part that comes first; a start while the id is taken is dropped and ends the chain.
        let rounds = EqualDelaysMiddleware.rounds
        await store.dispatch(Actions.StartEqualDelays(kind: kind))
        let success = await waitForCondition(timeout: 10) { await store.state.runs.equalDelayParts == 2 * rounds }
        await store.wait()

        #expect(success, "Both parts of every round should be reduced")
        #expect(probe.effectStarts == rounds, "A start from the reduce of the first part must run the effect")
        let failedRounds = (1...rounds).filter { probe.idTaken(at: .equalDelayPart(round: $0)) != false }
        #expect(failedRounds.isEmpty, "The id must be free once the first part of a round is reduced")
    }

    @Test("Equal delayed parts of one value do not free the id while the next value is pending")
    func equalDelaysOfOneValueKeepIdForNextValue() async throws {
        let probe = StreamProbe()
        let store = await TestStore(initial: AppState())
        let subscribed = OSAllocatedUnfairLock<StreamMiddleware?>(initialState: nil)
        await store.subscribe(buildMiddlewares: { store in
            let middleware = StreamMiddleware(store: store, environment: probe)
            subscribed.withLock { $0 = middleware }
            return [middleware]
        })
        let middleware = try #require(subscribed.withLock { $0 })

        await store.dispatch(Actions.StartStream())
        var success = await waitForCondition { probe.subscriptions == 1 }
        #expect(success, "The stream should be subscribed")

        // The parts of the first value are reduced a second before the second value, after the stream has completed.
        probe.send(
            ActionGroup {
                Actions.EqualDelayPart(round: 1, index: 1)
                Actions.EqualDelayPart(round: 1, index: 2)
            }
            .with(delay: 0.1)
        )
        probe.send(Actions.StreamValue().with(delay: 1.1))
        probe.finish()
        success = await waitForCondition { await store.state.runs.equalDelayParts == 2 }
        #expect(success, "Both parts of the first value should be reduced")

        // `Ping` is handled on the middleware's queue after the releases of both parts. If this test ran late and the
        // second value is reduced already, the check says nothing.
        await store.dispatch(Actions.Ping())
        success = await waitForCondition { probe.pings == 1 }
        #expect(success, "The middleware should handle the ping")
        let isIdTaken = middleware.cancellations[Cancellation.stream] != nil
        if await store.state.runs.streamValues == 0 {
            #expect(isIdTaken, "The id must stay taken until the second value is reduced")
        }

        success = await waitForCondition { await store.state.runs.streamValues == 1 }
        #expect(success, "The second value should be reduced")
        success = await waitForCondition { middleware.cancellations.isEmpty }
        #expect(success, "The id should be released once the second value is reduced")
    }

    /// The store reduces nothing for an empty group, so the id must be freed without a reduce.
    @Test("An effect whose result is an empty group frees the id", arguments: EffectKind.allCases)
    func emptyResultReleasesId(kind: EffectKind) async throws {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        let subscribed = OSAllocatedUnfairLock<EmptyResultMiddleware?>(initialState: nil)
        await store.subscribe(buildMiddlewares: { store in
            let middleware = EmptyResultMiddleware(store: store, environment: probe)
            subscribed.withLock { $0 = middleware }
            return [middleware]
        })
        let middleware = try #require(subscribed.withLock { $0 })

        await store.dispatch(Actions.StartEmptyResult(kind: kind))
        await store.wait()
        #expect(probe.effectStarts == 1, "The first start must run the effect")
        #expect(middleware.cancellations.isEmpty, "The id must be free after an empty result")

        await store.dispatch(Actions.StartEmptyResult(kind: kind))
        await store.wait()
        #expect(probe.effectStarts == 2, "The second start must run the effect again")
        #expect(middleware.cancellations.isEmpty, "The id must be free after the second empty result")
    }

    @Test("A polling flow with an animated tick runs the effect once per tick")
    func animatedPollingEffectRunsOncePerTick() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(AnimatedPollingMiddleware.self, environment: probe)

        await store.dispatch(Actions.StartPolling())
        let success = await waitForCondition { await store.state.polling == .done }
        await store.wait()

        #expect(success, "Polling should finish after three ticks")
        #expect(await store.state.runs.pollingTicks == 3, "The store must reduce exactly three ticks")
        #expect(probe.effectStarts == 3, "The polling effect must run exactly three times")
    }

    @Test("A Combine polling flow with an animated tick runs the effect once per tick")
    func combineAnimatedPollingEffectRunsOncePerTick() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(CombineAnimatedPollingMiddleware.self, environment: probe)

        await store.dispatch(Actions.StartPolling())
        let success = await waitForCondition { await store.state.polling == .done }
        await store.wait()

        #expect(success, "Polling should finish after three ticks")
        #expect(await store.state.runs.pollingTicks == 3, "The store must reduce exactly three ticks")
        #expect(probe.effectStarts == 3, "The polling effect must run exactly three times")
    }

    /// Such an effect dispatches nothing, so the middleware must leave the test group without a dispatch.
    @Test("A cancelled effect that throws another error than CancellationError does not hold the test group")
    func cancelledEffectThrowingAnotherErrorLeavesTestGroup() async {
        let probe = EffectProbe()
        let store = await TestStore(initial: AppState())
        await store.subscribe(RequestMiddleware.self, environment: probe)

        await store.dispatch(Actions.StartRequest())
        let success = await waitForCondition { probe.effectStarts == 1 }
        #expect(success, "The request should start")

        await store.dispatch(Actions.CancelRequest())
        let waited = await ContinuousClock().measure {
            await store.wait()
        }
        #expect(waited < .seconds(2), "`wait()` must return well before its timeout of 4 seconds")

        await store.dispatch(Actions.StartRequest())
        await store.wait()
        #expect(probe.effectStarts == 2, "A start after the cancellation must run the effect")
        #expect(await store.state.runs.requestResults == 1)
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
        var streamValues = 0
        var mixedImmediate = 0
        var mixedDelayed = 0
        var shortDelayed = 0
        var longDelayed = 0
        var equalDelayParts = 0
        var requestResults = 0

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

            case is Actions.StreamValue:
                streamValues += 1

            case is Actions.MixedImmediatePart:
                mixedImmediate += 1

            case is Actions.MixedDelayedPart:
                mixedDelayed += 1

            case is Actions.ShortDelayedPart:
                shortDelayed += 1

            case is Actions.LongDelayedPart:
                longDelayed += 1

            case is Actions.EqualDelayPart:
                equalDelayParts += 1

            case is Actions.RequestDone:
                requestResults += 1

            case let action as Actions.DidCancelEffect where action.cancellation == Cancellation.gated:
                gatedCancellations += 1

            default:
                break
            }
        }
    }

    enum Cancellation: Hashable, Sendable {
        case flowA, flowB, polling, search, gated, stream, delayedResult, equalDelays, emptyResult, request
    }

    enum EffectKind: CaseIterable, Sendable {
        case concurrency, combine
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
    struct StartStream: Action {}
    struct StreamValue: Action {}
    struct Ping: Action {}
    struct StartMixedResult: Action {}
    struct MixedImmediatePart: Action {}
    struct MixedDelayedPart: Action {}
    struct StartDelayedOnlyResult: Action {}
    struct CheckDelayedId: Action {}
    struct ShortDelayedPart: Action {}
    struct LongDelayedPart: Action {}
    struct StartEqualDelays: Action { let kind: MiddlewareEffectReentryTests.EffectKind }
    /// The index tells the parts of a round apart: a group drops equal actions.
    struct EqualDelayPart: Action { let round: Int, index: Int }
    struct StartEmptyResult: Action { let kind: MiddlewareEffectReentryTests.EffectKind }
    struct StartRequest: Action {}
    struct CancelRequest: Action {}
    struct RequestDone: Action {}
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

    final class CombinePollingMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: Void!

        func scope(for state: AppState) -> Scope {
            state.polling
        }

        func observe(state: AppState) {
            if case .loading = state.polling {
                execute(Effect(action: Actions.PollingTick()), cancellation: Cancellation.polling)
            }
        }
    }

    /// Runs the test's stream on `StartStream` and records each `Ping` it handles.
    final class StreamMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: StreamProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> StreamProbe { StreamProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> StreamProbe { StreamProbe() }

        func reduce(_ action: some Action, for state: AppState) {
            switch action {
            case is Actions.StartStream:
                run(environment.publisher, cancellation: Cancellation.stream)

            case is Actions.Ping:
                environment.recordPing()

            default:
                break
            }
        }
    }

    /// Starts effects whose results carry delayed parts. From the reduce of the first effect's earliest part it reads
    /// whether the id is taken and starts the effect again.
    final class DelayedResultMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        private var isIdTaken: Bool {
            cancellations[Cancellation.delayedResult] != nil
        }

        func reduce(_ action: some Action, for state: AppState) {
            switch action {
            case is Actions.StartMixedResult:
                startMixedResult()

            case is Actions.MixedImmediatePart where environment.effectStarts == 1:
                environment.record(idTaken: isIdTaken, at: .immediatePart)
                startMixedResult()

            case is Actions.StartDelayedOnlyResult:
                startDelayedOnlyResult()

            case is Actions.CheckDelayedId where state.runs.shortDelayed == 0:
                environment.record(idTaken: isIdTaken, at: .beforeShortPart)

            case is Actions.ShortDelayedPart where environment.effectStarts == 1:
                environment.record(idTaken: isIdTaken, at: .shortPart)
                startDelayedOnlyResult()

            default:
                break
            }
        }

        private func startMixedResult() {
            execute(flowId: AnyHashable(Cancellation.delayedResult), cancellation: Cancellation.delayedResult) { [environment] _ in
                environment!.recordEffectStart()
                return ActionGroup {
                    Actions.MixedImmediatePart()
                    Actions.MixedDelayedPart().with(delay: 1)
                }
            }
        }

        private func startDelayedOnlyResult() {
            // The longer delay is listed first.
            execute(flowId: AnyHashable(Cancellation.delayedResult), cancellation: Cancellation.delayedResult) { [environment] _ in
                environment!.recordEffectStart()
                return ActionGroup {
                    Actions.LongDelayedPart().with(delay: 1.5)
                    Actions.ShortDelayedPart().with(delay: 0.5)
                }
            }
        }
    }

    /// Runs an effect whose result is two parts with equal delays, `rounds` times in a row. From the reduce of the part
    /// that comes first it reads whether the id is taken and starts the next round.
    final class EqualDelaysMiddleware: Middleware<AppState>, @unchecked Sendable {
        static let rounds = 20

        var environment: EffectProbe!

        // Both are used only in `reduce`, on the middleware's queue.
        private var kind = EffectKind.concurrency
        private var currentRound = 1

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func reduce(_ action: some Action, for state: AppState) {
            switch action {
            case let action as Actions.StartEqualDelays:
                kind = action.kind
                startCurrentRound()

            // The other part of the round comes when the next round is already current.
            case let action as Actions.EqualDelayPart where action.round == currentRound:
                environment.record(
                    idTaken: cancellations[Cancellation.equalDelays] != nil,
                    at: .equalDelayPart(round: currentRound)
                )
                currentRound += 1
                if currentRound <= Self.rounds {
                    startCurrentRound()
                }

            default:
                break
            }
        }

        private func startCurrentRound() {
            let id = Cancellation.equalDelays
            let result = ActionGroup {
                Actions.EqualDelayPart(round: currentRound, index: 1)
                Actions.EqualDelayPart(round: currentRound, index: 2)
            }
            .with(delay: 0.05)

            switch kind {
            case .concurrency:
                execute(flowId: AnyHashable(id), cancellation: id) { [environment] _ in
                    environment!.recordEffectStart()
                    return result
                }

            case .combine:
                execute(environment.recordingStart(of: Effect(action: result)), cancellation: id)
            }
        }
    }

    /// Starts effects whose result is an empty group.
    final class EmptyResultMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func reduce(_ action: some Action, for state: AppState) {
            guard let action = action as? Actions.StartEmptyResult else {
                return
            }

            let id = Cancellation.emptyResult
            switch action.kind {
            case .concurrency:
                execute(flowId: AnyHashable(id), cancellation: id) { [environment] _ in
                    environment!.recordEffectStart()
                    return ActionGroup()
                }

            case .combine:
                execute(environment.recordingStart(of: Effect(action: ActionGroup())), cancellation: id)
            }
        }
    }

    /// Polls like `PollingMiddleware`, but the tick is animated: the store then calls `observe(state:)` twice for one
    /// reduction, before and after it releases the cancellation id.
    final class AnimatedPollingMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func scope(for state: AppState) -> Scope {
            state.polling
        }

        func observe(state: AppState) {
            if case .loading = state.polling {
                execute(flowId: PollingFlow.id, cancellation: Cancellation.polling) { [environment] _ in
                    environment!.recordEffectStart()
                    await Task.yield()
                    return Actions.PollingTick().with(animation: .default)
                }
            }
        }
    }

    final class CombineAnimatedPollingMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func scope(for state: AppState) -> Scope {
            state.polling
        }

        func observe(state: AppState) {
            if case .loading = state.polling {
                let tick = Effect(action: Actions.PollingTick().with(animation: .default))
                execute(environment.recordingStart(of: tick), cancellation: Cancellation.polling)
            }
        }
    }

    /// Starts and cancels a request that reports its cancellation as `URLError(.cancelled)`, as `URLSession` does. The
    /// first request stays in flight until it is cancelled; any later one returns at once.
    final class RequestMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: EffectProbe!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> EffectProbe { EffectProbe() }

        func reduce(_ action: some Action, for state: AppState) {
            let id = Cancellation.request
            switch action {
            case is Actions.StartRequest:
                execute(flowId: AnyHashable(id), cancellation: id) { [environment] _ in
                    if environment!.recordEffectStart() == 1 {
                        do {
                            try await Task.sleep(nanoseconds: 10 * NSEC_PER_SEC)
                        } catch {
                            throw URLError(.cancelled)
                        }
                    }
                    return Actions.RequestDone()
                }

            case is Actions.CancelRequest:
                cancel(by: id)

            default:
                break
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
            var idChecks: [IdCheck: Bool] = [:]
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

        /// The Combine effect, recording an effect start on each subscription.
        func recordingStart(of effect: Effect) -> AnyPublisher<any Action, Never> {
            effect
                .handleEvents(receiveSubscription: { _ in self.recordEffectStart() })
                .eraseToAnyPublisher()
        }

        func recordCancel() { records.withLock { $0.cancelCalls += 1 } }
        func recordRunRequest() { records.withLock { $0.runRequests += 1 } }

        /// Where a middleware read whether the cancellation id was taken.
        enum IdCheck: Hashable, Sendable {
            case immediatePart, beforeShortPart, shortPart, equalDelayPart(round: Int)
        }

        func record(idTaken: Bool, at check: IdCheck) { records.withLock { $0.idChecks[check] = idTaken } }
        func idTaken(at check: IdCheck) -> Bool? { records.withLock { $0.idChecks[check] } }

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

    /// Feeds the stream that `StreamMiddleware` runs and counts its subscriptions and the pings the middleware handles.
    final class StreamProbe: @unchecked Sendable {
        // `PassthroughSubject` is thread-safe; the counters are guarded by the lock.
        private let subject = PassthroughSubject<any Action, Never>()
        private let counters = OSAllocatedUnfairLock(initialState: (subscriptions: 0, pings: 0))

        var subscriptions: Int { counters.withLock { $0.subscriptions } }
        var pings: Int { counters.withLock { $0.pings } }

        var publisher: AnyPublisher<any Action, Never> {
            subject
                .handleEvents(receiveSubscription: { [counters] _ in
                    counters.withLock { $0.subscriptions += 1 }
                })
                .eraseToAnyPublisher()
        }

        func send(_ action: any Action) { subject.send(action) }
        func finish() { subject.send(completion: .finished) }
        func recordPing() { counters.withLock { $0.pings += 1 } }
    }
}
