import Foundation
import os
import SwiftUI
import Testing
@testable import UDF
import UDFSwiftTesting

@Suite(.serialized, .timeLimit(.minutes(1))) struct DelayedActionTests {
    private struct TestStoreLogger: ActionLogger {
        var actionFilters: [ActionFilter] = [VerboseActionFilter()]
        var actionDescriptor: ActionDescriptor = StringDescribingActionDescriptor()

        func log(_ action: LoggingAction, description: String) {
            print("Reduce\t\t", description)
            print(
                "---------------------------------------------------------------------------------------------------------------------------------------------------------------------------"
            )
        }
    }

    private final class ActionCollectorLogger: ActionLogger, @unchecked Sendable {
        var actionFilters: [ActionFilter] = [VerboseActionFilter()]
        var actionDescriptor: ActionDescriptor = StringDescribingActionDescriptor()

        private let lock = OSAllocatedUnfairLock(initialState: [LoggingAction]())

        var actions: [LoggingAction] {
            lock.withLock { $0 }
        }

        func log(_ action: LoggingAction, description: String) {
            lock.withLock { $0.append(action) }
            print("Reduce\t\t", description)
        }
    }


    struct AppState: AppReducer {
        var dataForm = DataForm()
    }

    struct DataForm: UDF.Form {
        var title: String = ""
        var count: Int = 0
    }

    struct BindedAppState: AppReducer {
        var dataForm = DataForm()

        @BindableReducer(DataForm.self, bindedTo: DataContainer.self)
        var bindedForm
    }

    struct DataContainer: BindableContainer {
        typealias ContainerComponent = DataComponent

        let id: Int

        func scope(for state: BindedAppState) -> Scope { state.bindedForm[id] }
        func map(store: EnvironmentStore<BindedAppState>) -> ContainerComponent.Props { .init() }
    }

    struct DataComponent: Component {
        struct Props {}

        var props: Props
        var body: some View { EmptyView() }
    }

    enum BindedDelayOrder: CaseIterable {
        case delayThenBinded
        case bindedThenDelay
        case delayThenBindedThenSilent
        case delayThenBindedToInstance
        case delayInNestedGroupThenBinded

        func dispatch(_ action: some Action, delay: TimeInterval, to store: EnvironmentStore<BindedAppState>) {
            switch self {
            case .delayThenBinded:
                store.dispatch(action.with(delay: delay).binded(to: DataContainer.self, by: 1))
            case .bindedThenDelay:
                store.dispatch(action.binded(to: DataContainer.self, by: 1).with(delay: delay))
            case .delayThenBindedThenSilent:
                store.dispatch(action.with(delay: delay).binded(to: DataContainer.self, by: 1).silent())
            case .delayThenBindedToInstance:
                store.dispatch(action.with(delay: delay).binded(to: DataContainer(id: 1)))
            case .delayInNestedGroupThenBinded:
                store.dispatch(
                    ActionGroup {
                        ActionGroup {
                            action.with(delay: delay)
                        }
                    }
                    .binded(to: DataContainer.self, by: 1)
                )
            }
        }
    }

    @Test func whenActionHasDelay_DataShouldBeUpdatedAfterDelay() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        let delayedTitle = "delayed title1"
        let updatedTitle = "updated title"
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.title, value: delayedTitle).with(delay: 1))
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.title, value: updatedTitle))
        var success = await waitForCondition { store.state.dataForm.title == updatedTitle }
        #expect(success)

        success = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(success)
    }

    @Test func whenActionsHaveDelayInGroup_DataShouldBeUpdatedAfterDelay() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        let delayedTitle = "delayed title2"
        let count = 1
        store.dispatch(
            ActionGroup {
                Actions.UpdateFormField(keyPath: \DataForm.title, value: delayedTitle)
                    .with(delay: 1)

                Actions.UpdateFormField(keyPath: \DataForm.count, value: count)
                    .with(delay: 2)
            }
        )

        #expect(store.state.dataForm.title.isEmpty)

        var success = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(success)
        #expect(store.state.dataForm.count == 0)

        success = await waitForCondition { store.state.dataForm.count == count }
        #expect(success)
    }

    @Test func whenActionGroupHasDelay_DataShouldBeUpdatedAfterDelay() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        let delayedTitle = "delayed title3"
        let count = 1
        store.dispatch(
            ActionGroup {
                Actions.UpdateFormField(keyPath: \DataForm.title, value: delayedTitle)
                Actions.UpdateFormField(keyPath: \DataForm.count, value: count)
            }
            .with(delay: 1)
        )

        #expect(store.state.dataForm.title.isEmpty)

        var success = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(success)

        success = await waitForCondition { store.state.dataForm.count == count }
        #expect(success)
    }

    @Test func whenSomeActionInGroupHasDelay_OnlyThatActionIsDelayed() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        let delayedTitle = "delayed title4"
        let count = 1
        store.dispatch(
            ActionGroup {
                Actions.UpdateFormField(keyPath: \DataForm.title, value: delayedTitle)
                    .with(delay: 1)

                Actions.UpdateFormField(keyPath: \DataForm.count, value: count)
            }
        )

        #expect(store.state.dataForm.count == 0)
        #expect(store.state.dataForm.title.isEmpty)

        var success = await waitForCondition { store.state.dataForm.count == count }
        #expect(success)
        #expect(store.state.dataForm.title.isEmpty)

        success = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(success)
    }

    @Test func delayedActionsDDOS() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.count, value: 1).with(delay: 1))
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.count, value: 2).with(delay: 2))
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.count, value: 3).with(delay: 3))
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.count, value: 4).with(delay: 4))
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.count, value: 5).with(delay: 5))

        #expect(store.state.dataForm.count == 0)

        var success = await waitForCondition { store.state.dataForm.count == 1 }
        #expect(success)

        success = await waitForCondition { store.state.dataForm.count == 2 }
        #expect(success)

        success = await waitForCondition { store.state.dataForm.count == 3 }
        #expect(success)

        success = await waitForCondition { store.state.dataForm.count == 4 }
        #expect(success)

        success = await waitForCondition { store.state.dataForm.count == 5 }
        #expect(success)
    }

    @Test func delayedActionsAndRegularDispatchWithActionGroup() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())
        let clock = ContinuousClock()
        let start = clock.now
        let delay: TimeInterval = 1
        let timingTolerance = 0.15

        let titleText = "title"
        let updatedTitleText = "updated title"
        store.dispatch {
            Actions.UpdateFormField(keyPath: \DataForm.title, value: titleText)
            Actions.UpdateFormField(keyPath: \DataForm.title, value: updatedTitleText).with(delay: delay)
            Actions.UpdateFormField(keyPath: \DataForm.count, value: 10).with(delay: delay)
        }

        var success = await waitForCondition { store.state.dataForm.title == titleText }
        #expect(success, "Regular action should be reduced without waiting for delayed actions")
        var elapsed = start.duration(to: clock.now)
        #expect(
            (Duration.seconds(0)...Duration.seconds(timingTolerance)).contains(elapsed),
            "Regular actions should execute immediately"
        )
        #expect(success, "Regular action should be reduced without waiting for delayed actions")
        success = await waitForCondition(timeout: 1 + timingTolerance) {
            store.state.dataForm.title == updatedTitleText && store.state.dataForm.count == 10
        }
        #expect(success, "Delayed actions should complete within the 1 second delay tolerance")

        elapsed = start.duration(to: clock.now)
        #expect(
            (Duration.seconds(delay - timingTolerance)...Duration.seconds(delay + timingTolerance)).contains(elapsed),
            "Expected elapsed time to stay within the delay tolerance window"
        )
    }

    @Test func delayedActionsAndRegularDispatchWithSeparateDispatching() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())
        let clock = ContinuousClock()
        let start = clock.now
        let delay: TimeInterval = 1
        let timingTolerance = 0.15

        let titleText = "title"
        let updatedTitleText = "updated title"
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.title, value: titleText))
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.title, value: updatedTitleText).with(delay: delay))
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.count, value: 10).with(delay: delay))

        var success = await waitForCondition { store.state.dataForm.title == titleText }
        #expect(success, "Regular action should be reduced without waiting for delayed actions")
        var elapsed = start.duration(to: clock.now)
        #expect(
            (Duration.seconds(0)...Duration.seconds(timingTolerance)).contains(elapsed),
            "Regular actions should execute immediately"
        )
        success = await waitForCondition { store.state.dataForm.title == updatedTitleText && store.state.dataForm.count == 10 }
        #expect(success, "All delayed and regular actions should complete without hanging")

        elapsed = start.duration(to: clock.now)
        #expect(
            (Duration.seconds(delay - timingTolerance)...Duration.seconds(delay + timingTolerance)).contains(elapsed),
            "Expected elapsed time to stay within the delay tolerance window"
        )
    }

    @Test func whenActionGroupHasDelayAndChildHasAnimation_BothShouldBePreserved() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        let delayedTitle = "delayed animated title"
        let sentinelTitle = "sentinel title"
        
        let clock = ContinuousClock()
        let start = clock.now

        store.dispatch(
            ActionGroup {
                Actions.UpdateFormField(keyPath: \DataForm.title, value: delayedTitle)
                    .with(animation: .bouncy)
            }
            .with(delay: 1)
        )

        // Dispatch an immediate action after the delayed action
        store.dispatch(Actions.UpdateFormField(keyPath: \DataForm.title, value: sentinelTitle))

        // Wait for the immediate action to be reduced first (proves the delayed action is delayed)
        let sentinelSuccess = await waitForCondition { store.state.dataForm.title == sentinelTitle }
        #expect(sentinelSuccess)

        // Wait for the delayed action to be reduced
        let success = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(success)

        let elapsed = start.duration(to: clock.now)
        #expect(
            elapsed >= .seconds(1),
            "expected delayed action to be applied after at least 1 second"
        )
    }

    private func getDismissAction(title: String, count: Int) -> any Action {
        ActionGroup {
            Actions.UpdateFormField(keyPath: \DataForm.title, value: title)
            Actions.UpdateFormField(keyPath: \DataForm.count, value: count)
        }
    }

    @Test func whenFunctionReturnsAnyActionWithNestedGroupsAndDelay_DataShouldBeUpdatedAfterDelay() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        let delayedTitle = "delayed group-in-group title"
        let count = 42
        
        let action = getDismissAction(title: delayedTitle, count: count)
        
        let clock = ContinuousClock()
        let start = clock.now

        store.dispatch(
            ActionGroup {
                action
            }
            .with(delay: 1)
        )

        #expect(store.state.dataForm.title.isEmpty)
        #expect(store.state.dataForm.count == 0)

        let successTitle = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(successTitle)

        let successCount = await waitForCondition { store.state.dataForm.count == count }
        #expect(successCount)

        let elapsed = start.duration(to: clock.now)
        #expect(
            elapsed >= .seconds(1),
            "expected delayed action to be applied after at least 1 second"
        )
    }

    @Test func whenDeeplyNestedActionGroupsHaveDelay_DataShouldBeUpdatedAfterDelay() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())

        let delayedTitle = "deeply delayed title"
        let count = 100
        
        // Level 4 nested groups
        let action = ActionGroup {
            ActionGroup {
                ActionGroup {
                    ActionGroup {
                        Actions.UpdateFormField(keyPath: \DataForm.title, value: delayedTitle)
                        Actions.UpdateFormField(keyPath: \DataForm.count, value: count)
                    }
                }
            }
        }
        
        let clock = ContinuousClock()
        let start = clock.now

        store.dispatch(action.with(delay: 1))

        #expect(store.state.dataForm.title.isEmpty)
        #expect(store.state.dataForm.count == 0)

        let successTitle = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(successTitle)

        let successCount = await waitForCondition { store.state.dataForm.count == count }
        #expect(successCount)

        let elapsed = start.duration(to: clock.now)
        #expect(
            elapsed >= .seconds(1),
            "expected delayed action to be applied after at least 1 second"
        )
    }

    @Test func whenNestedGroupsHaveDifferentModifiersAndOuterHasDelay_AllModifiersShouldBePreserved() async throws {
        let logger = ActionCollectorLogger()
        let store = EnvironmentStore(initial: AppState(), logger: logger)

        let delayedTitle = "delayed title"
        let count = 42
        
        let clock = ContinuousClock()
        let start = clock.now

        store.dispatch(
            ActionGroup {
                // Animated group
                ActionGroup {
                    Actions.UpdateFormField(keyPath: \DataForm.title, value: delayedTitle)
                }
                .with(animation: .bouncy)

                // Silent group
                ActionGroup {
                    Actions.UpdateFormField(keyPath: \DataForm.count, value: count)
                }
                .silent()
            }
            .with(delay: 1)
        )

        // Wait for both updates to be reduced
        let success1 = await waitForCondition { store.state.dataForm.title == delayedTitle }
        #expect(success1)

        let success2 = await waitForCondition { store.state.dataForm.count == count }
        #expect(success2)

        let elapsed = start.duration(to: clock.now)
        #expect(
            elapsed >= .seconds(1),
            "expected delayed action to be applied after at least 1 second"
        )

        // Verify the properties on the leaf actions recorded by the logger
        let animatedAction = logger.actions.first { action in
            if let updateAction = action.value as? Actions.UpdateFormField<DataForm> {
                return updateAction.keyPath == \DataForm.title
            }
            return false
        }
        #expect(animatedAction != nil)
        #expect(animatedAction?.internalAction.animation != nil)

        let silentAction = logger.actions.first { action in
            if let updateAction = action.value as? Actions.UpdateFormField<DataForm> {
                return updateAction.keyPath == \DataForm.count
            }
            return false
        }
        #expect(silentAction != nil)
        #expect(silentAction?.internalAction.silent == true)
    }

    @Test func whenEmptyActionGroupHasDelay_ShouldNotCrash() async throws {
        let store = EnvironmentStore(initial: AppState(), logger: TestStoreLogger())
        
        store.dispatch(
            ActionGroup {}
                .with(delay: 1)
        )
        
        // Ensure execution continues normally
        #expect(true)
    }

    @Test func whenBindedGroupHasDelayedAction_OnlyThatActionIsDelayed() async {
        let store = EnvironmentStore(initial: BindedAppState(), logger: TestStoreLogger())
        store.dispatch(Actions._OnContainerDidLoad(containerType: DataContainer.self, id: 1))

        let title = "binded title"
        let count = 1
        store.dispatch(
            ActionGroup {
                Actions.UpdateFormField(keyPath: \DataForm.title, value: title)
                Actions.UpdateFormField(keyPath: \DataForm.count, value: count).with(delay: 1)
            }
            .binded(to: DataContainer.self, by: 1)
        )

        var success = await waitForCondition { store.state.bindedForm[1]?.title == title && store.state.dataForm.title == title }
        #expect(success, "Regular action should be reduced without waiting for the delayed action")

        await sleep(for: 0.3)
        #expect(store.state.bindedForm[1]?.count == 0, "Delayed action should not reach the binded reducer before the delay")
        #expect(store.state.dataForm.count == 0, "Delayed action should not reach the global reducer before the delay")

        success = await waitForCondition { store.state.bindedForm[1]?.count == count && store.state.dataForm.count == count }
        #expect(success, "Delayed action should be reduced after the delay")
    }

    @Test(arguments: BindedDelayOrder.allCases)
    func whenBindedActionHasDelay_ItShouldBeReducedOnceAfterDelay(order: BindedDelayOrder) async {
        let logger = ActionCollectorLogger()
        let store = EnvironmentStore(initial: BindedAppState(), logger: logger)
        store.dispatch(Actions._OnContainerDidLoad(containerType: DataContainer.self, id: 1))

        let count = 1
        order.dispatch(Actions.UpdateFormField(keyPath: \DataForm.count, value: count), delay: 0.5, to: store)

        await sleep(for: 0.2)
        #expect(store.state.bindedForm[1]?.count == 0, "Delayed action should not reach the binded reducer before the delay")
        #expect(store.state.dataForm.count == 0, "Delayed action should not reach the global reducer before the delay")

        let success = await waitForCondition { store.state.bindedForm[1]?.count == count && store.state.dataForm.count == count }
        #expect(success, "Delayed action should be reduced after the delay")

        // Leave time for an unexpected second reduce
        await sleep(for: 0.3)
        #expect(logger.actions.filter { $0.value is Actions.UpdateFormField<DataForm> }.count == 1)
        #expect(logger.actions.filter { $0.value is Actions._BindableAction<Int> }.count == 1)
    }

    @Test func whenBindedDelayedActionEqualsImmediateAction_BothShouldBeReduced() async {
        let logger = ActionCollectorLogger()
        let store = EnvironmentStore(initial: BindedAppState(), logger: logger)
        store.dispatch(Actions._OnContainerDidLoad(containerType: DataContainer.self, id: 1))

        let action = Actions.UpdateFormField(keyPath: \DataForm.count, value: 1)
        store.dispatch(
            ActionGroup {
                action
                action.binded(to: DataContainer.self, by: 1).with(delay: 0.5)
            }
        )

        await sleep(for: 0.2)
        #expect(store.state.dataForm.count == 1, "Immediate action should not be dropped because of the equal delayed action")
        #expect(store.state.bindedForm[1]?.count == 0, "Delayed action should not reach the binded reducer before the delay")

        let success = await waitForCondition { store.state.bindedForm[1]?.count == 1 }
        #expect(success, "Delayed action should be reduced after the delay")
        #expect(logger.actions.filter { $0.value is Actions.UpdateFormField<DataForm> }.count == 2)
    }

    @Test func whenBindedGroupHasEqualImmediateAndDelayedActions_BothShouldBeReduced() async {
        let logger = ActionCollectorLogger()
        let store = EnvironmentStore(initial: BindedAppState(), logger: logger)
        store.dispatch(Actions._OnContainerDidLoad(containerType: DataContainer.self, id: 1))

        let action = Actions.UpdateFormField(keyPath: \DataForm.count, value: 1)
        store.dispatch(
            ActionGroup {
                action
                action.with(delay: 0.5)
            }
            .binded(to: DataContainer.self, by: 1)
        )

        await sleep(for: 0.2)
        #expect(store.state.dataForm.count == 1, "Immediate action should not be dropped because of the equal delayed action")
        #expect(store.state.bindedForm[1]?.count == 1, "Immediate action should reach the binded reducer before the delay")

        let success = await waitForCondition {
            logger.actions.filter { $0.value is Actions._BindableAction<Int> }.count == 2 &&
                logger.actions.filter { $0.value is Actions.UpdateFormField<DataForm> }.count == 2
        }
        #expect(success, "Delayed action should be reduced after the delay")
    }

    @Test func whenDelayedActionIsBindedTwice_ItShouldReachTheGlobalReducerAfterDelay() async {
        let logger = ActionCollectorLogger()
        let store = EnvironmentStore(initial: BindedAppState(), logger: logger)
        store.dispatch(Actions._OnContainerDidLoad(containerType: DataContainer.self, id: 1))

        store.dispatch(
            Actions.UpdateFormField(keyPath: \DataForm.count, value: 1)
                .with(delay: 0.5)
                .binded(to: DataContainer.self, by: 1)
                .binded(to: DataContainer.self, by: 2)
        )

        await sleep(for: 0.2)
        #expect(store.state.dataForm.count == 0, "Delayed action should not reach the global reducer before the delay")

        let success = await waitForCondition(timeout: 2) { store.state.dataForm.count == 1 && store.state.bindedForm[1]?.count == 1 }
        #expect(success, "Delayed action should reach both the global and the binded reducer after the delay")

        // Leave time for an unexpected second reduce
        await sleep(for: 0.3)
        #expect(logger.actions.filter { $0.value is Actions.UpdateFormField<DataForm> }.count == 1)
    }

    @Test func whenModifiersAreSetBeforeBinded_TheyShouldBePreserved() async {
        let verboseLogger = ActionCollectorLogger()
        let defaultLogger = ActionCollectorLogger()
        defaultLogger.actionFilters = [DefaultActionFilter()]
        let store = EnvironmentStore(initial: BindedAppState(), loggers: [verboseLogger, defaultLogger])
        store.dispatch(Actions._OnContainerDidLoad(containerType: DataContainer.self, id: 1))

        let title = "animated title"
        let count = 1
        store.dispatch(
            ActionGroup {
                Actions.UpdateFormField(keyPath: \DataForm.title, value: title).with(animation: .bouncy)

                ActionGroup {
                    Actions.UpdateFormField(keyPath: \DataForm.count, value: count).silent()
                }
            }
            .binded(to: DataContainer.self, by: 1)
        )

        let success = await waitForCondition {
            store.state.bindedForm[1]?.title == title && store.state.dataForm.title == title &&
                store.state.bindedForm[1]?.count == count && store.state.dataForm.count == count
        }
        #expect(success, "Both actions should reach the binded and the global reducer")

        func loggedActions(for keyPath: PartialKeyPath<DataForm>, in logger: ActionCollectorLogger) -> [InternalAction] {
            logger.actions.map(\.internalAction).filter { action in
                let value = (action.value as? Actions._BindableAction<Int>)?.value ?? action.value
                return (value as? Actions.UpdateFormField<DataForm>)?.keyPath == keyPath
            }
        }

        // Each action is reduced twice, as the bindable action and as the unwrapped one
        let animatedActions = loggedActions(for: \.title, in: verboseLogger)
        #expect(animatedActions.count == 2)
        #expect(animatedActions.allSatisfy { $0.animation == .bouncy && !$0.silent })

        let silentActions = loggedActions(for: \.count, in: verboseLogger)
        #expect(silentActions.count == 2)
        #expect(silentActions.allSatisfy { $0.silent && $0.animation == nil })

        #expect(loggedActions(for: \.title, in: defaultLogger).count == 1, "Regular action should be logged")
        #expect(loggedActions(for: \.count, in: defaultLogger).isEmpty, "Silent action should not be logged")
    }
}
