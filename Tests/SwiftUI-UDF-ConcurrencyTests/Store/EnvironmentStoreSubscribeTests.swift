import Foundation
import os
import Testing
import UDF
import UDFSwiftTesting

private extension Actions {
    struct AppDidLaunch: Action {}
    struct ScreenDidOpen: Action {}
}

/// `subscribe` blocks its caller so that an action dispatched after it finds every middleware of that call. An app depends
/// on it: it subscribes its middlewares and dispatches the launch action in the next line.
///
/// `ScreenDidOpen` proves that a missed action is lost, not late: the store and the queue of a middleware are serial, so a
/// middleware that has the later action got the earlier one before it, or never. Such a middleware is only told the state
/// after the launch, through `observe(state:)`.
@Suite struct EnvironmentStoreSubscribeTests {
    struct AppState: AppReducer {
        var launchForm = LaunchForm()
    }

    struct LaunchForm: UDF.Form {
        var isLaunched = false

        mutating func reduce(_ action: some Action) {
            if action is Actions.AppDidLaunch {
                isLaunched = true
            }
        }
    }

    /// The creation takes longer than the 0.2 seconds for which `subscribe` waits.
    @Test(arguments: [ActionPriority.default, .userInteractive])
    @MainActor func actionAfterSubscribeReachesMiddlewareThatIsCreatedSlowly(priority: ActionPriority) async {
        let store = EnvironmentStore(initial: AppState(), loggers: [])
        let journal = Journal()

        store.subscribe { store in
            FastMiddleware(store: store, environment: journal)
            SlowMiddleware(store: store, environment: journal)
        }
        store.dispatch(Actions.AppDidLaunch(), priority: priority)
        await dispatchUntilReceived(Actions.ScreenDidOpen(), by: ["FastMiddleware", "SlowMiddleware"], in: journal, store: store)

        #expect(journal.entries(of: "FastMiddleware").contains("reduce AppDidLaunch"))
        #expect(journal.entries(of: "SlowMiddleware").contains("reduce AppDidLaunch"))
    }
}

// MARK: - Help Methods
private extension EnvironmentStoreSubscribeTests {
    @MainActor func dispatchUntilReceived(
        _ action: some Action,
        by middlewares: [String],
        in journal: Journal,
        store: EnvironmentStore<AppState>
    ) async {
        await waitForMainActorCondition(timeout: 30) {
            store.dispatch(action)
            return middlewares.allSatisfy { journal.entries(of: $0).contains("reduce \(type(of: action))") }
        }
    }
}

// MARK: - Middlewares
extension EnvironmentStoreSubscribeTests {
    /// What each middleware was told, in order.
    final class Journal: Sendable {
        private let entries = OSAllocatedUnfairLock<[(middleware: String, entry: String)]>(initialState: [])

        func add(_ entry: String, of middleware: String) {
            entries.withLock { $0.append((middleware, entry)) }
        }

        func entries(of middleware: String) -> [String] {
            entries.withLock { $0.filter { $0.middleware == middleware }.map(\.entry) }
        }
    }

    class RecordingMiddleware: Middleware<AppState>, @unchecked Sendable {
        var environment: Journal!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> Journal { Journal() }
        static func buildTestEnvironment(for store: some Store<AppState>) -> Journal { Journal() }

        func scope(for state: AppState) -> Scope {
            state.launchForm
        }

        func observe(state: AppState) {
            environment.add("observe isLaunched=\(state.launchForm.isLaunched)", of: "\(type(of: self))")
        }

        func reduce(_ action: some Action, for state: AppState) {
            environment.add("reduce \(type(of: action))", of: "\(type(of: self))")
        }
    }

    final class FastMiddleware: RecordingMiddleware, @unchecked Sendable {}

    final class SlowMiddleware: RecordingMiddleware, @unchecked Sendable {
        required init(store: some Store<AppState>, queue: DispatchQueue) {
            Thread.sleep(forTimeInterval: 0.5)
            super.init(store: store, queue: queue)
        }
    }
}
