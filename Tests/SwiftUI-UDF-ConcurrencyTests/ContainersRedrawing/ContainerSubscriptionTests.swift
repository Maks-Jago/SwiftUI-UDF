import SwiftUI
@testable import UDF
import Testing
import UDFSwiftTesting

/// A container reads its scope when it is created and hears about later changes through its subscription to the store.
/// No change may be lost between the two, and changes must come in the order of the store: nothing else corrects the
/// container until the next change. The races are narrow, so every test repeats its step many times.
@Suite struct ContainerSubscriptionTests {
    struct AppState: AppReducer {
        var counterForm = CounterForm()
    }

    struct CounterForm: UDF.Form {
        var value: Int = 0
    }

    /// 50 containers are created in one turn of the main thread, as a list screen does, while a change is on its way.
    @Test @MainActor func containersGetChangeThatArrivesDuringTheirCreation() async {
        let store = EnvironmentStore(initial: AppState(), loggers: [])

        for value in 1...150 {
            store.dispatch(Actions.UpdateFormField(keyPath: \CounterForm.value, value: value))
            let containerStates = (0..<50).map { _ in ContainerState(store: store, scope: scope(for:)) }

            await waitForMainActorCondition(timeout: 30) { store.state.counterForm.value == value }
            let areCurrent = await waitForMainActorCondition {
                containerStates.allSatisfy { $0.currentScope?.isEqual(scope(for: store.state)) == true }
            }
            #expect(areCurrent, "A container keeps the scope it had before change \(value)")
            guard areCurrent else {
                return
            }
        }
    }

    /// When an older change comes after a newer one and both are the last, a container keeps the older scope.
    @Test @MainActor func subscriberGetsChangesInOrder() async {
        final class Received: @unchecked Sendable {
            var values: [Int] = []
        }

        let store = EnvironmentStore(initial: AppState(), loggers: [])
        let received = Received()
        _ = store.add { _, newState, _ in
            received.values.append(newState.counterForm.value)
        }

        for value in 1...2000 {
            store.dispatch(Actions.UpdateFormField(keyPath: \CounterForm.value, value: value))
        }
        await waitForMainActorCondition(timeout: 30) { received.values.contains(2000) }

        let wrongPairs = zip(received.values, received.values.dropFirst()).filter { $0 > $1 }
        #expect(received.values.contains(2000), "The last change must arrive")
        #expect(wrongPairs.count == 0, "An older change came after a newer one")
    }

    /// A container removes its subscription in its deinit, which can come right after its creation.
    @Test @MainActor func removedSubscriberIsReleased() async {
        final class Token: Sendable {}
        final class WeakToken {
            weak var value: Token?

            init(value: Token) {
                self.value = value
            }
        }

        let store = EnvironmentStore(initial: AppState(), loggers: [])
        var tokens: [WeakToken] = []
        for _ in 1...3000 {
            let token = Token()
            tokens.append(WeakToken(value: token))
            let key = store.add { [token] _, _, _ in withExtendedLifetime(token) {} }
            store.removeSubscriber(forKey: key)
        }

        await waitForMainActorCondition { tokens.allSatisfy { $0.value == nil } }
        #expect(tokens.filter { $0.value != nil }.count == 0, "A removed subscriber must not stay in the store")
    }
}

// MARK: - Help Methods
private extension ContainerSubscriptionTests {
    @ScopeBuilder @Sendable
    func scope(for state: AppState) -> Scope {
        state.counterForm
    }
}
