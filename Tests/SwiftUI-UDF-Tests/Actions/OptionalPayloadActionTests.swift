//===--- OptionalPayloadActionTests.swift ---------------------------------===//
//
// This source file is part of the UDF open source project
//
// Copyright (c) 2026 You are launched
// Licensed under Apache License v2.0
//
// See https://opensource.org/licenses/Apache-2.0 for license information
//
//===----------------------------------------------------------------------===//

import SwiftUI
@testable import UDF
import UDFSwiftTesting
import Testing
import os

@Suite(.serialized, .timeLimit(.minutes(1))) struct OptionalPayloadActionTests {
    // MARK: - Payloads

    @Test(arguments: ActionCase.withPayload)
    func whenPayloadIsOptional_PlainActionShouldBeDelivered(_ testCase: ActionCase) async throws {
        let plain = try #require(testCase.plain)
        let optionalResult = await Fixture().deliver(testCase.optional)
        let plainResult = await Fixture().deliver(plain)

        #expect(optionalResult.logged.count == 1)
        #expect(optionalResult.logged.contains { areEqual($0.value, plain) })
        #expect(optionalResult.observed.count == 1)
        #expect(optionalResult.observed.contains { areEqual($0, plain) })
        #expect(optionalResult.state == plainResult.state)
    }

    @Test(arguments: ActionCase.withoutPayload)
    func whenPayloadIsNil_NothingShouldBeDelivered(_ testCase: ActionCase) async {
        let result = await Fixture().deliver(testCase.optional)

        #expect(result.logged.isEmpty)
        #expect(result.observed.isEmpty)
        #expect(result.state == Fixture.initialState)
    }

    @Test func whenActionIsNotStorageAction_OptionalPayloadShouldBeKept() async {
        let updateField = Actions.UpdateFormField(keyPath: \EntriesForm.note, value: nil)
        let custom = CustomAction(item: Entry?.none)
        let result = await Fixture().deliver(ActionGroup {
            updateField
            custom
        })

        #expect(result.logged.count == 2)
        #expect(result.logged.contains { areEqual($0.value, updateField) })
        #expect(result.logged.contains { areEqual($0.value, custom) })
        #expect(result.state.entriesForm.note == nil)
    }

    // MARK: - Dispatch paths

    @Test func whenActionsAreGrouped_OnlyNilPayloadsShouldBeDropped() async {
        let result = await Fixture().deliver(ActionGroup {
            Actions.DidLoadItem(item: Entry(1) as Entry?)
            Actions.DidLoadItem(item: Entry?.none)
            ActionGroup {
                Actions.DidUpdateItem(item: Entry(2) as Entry?)
                Actions.DidUpdateItem(item: Entry?.none)
                Actions.DidLoadItem(item: Entry(3))
            }
        })

        #expect(result.logged.count == 3)
        #expect(result.observed.count == 3)
        #expect(Set(result.state.allEntries.byId.keys) == [Entry(1).id, Entry(2).id, Entry(3).id])
    }

    @Test func whenActionHasAnimationAndIsSilent_BothShouldBeKept() async throws {
        let result = await Fixture().deliver(
            Actions.DidLoadItem(item: Entry(1) as Entry?)
                .with(animation: .default)
                .silent()
        )

        let action = try #require(result.logged.first)
        #expect(result.logged.count == 1)
        #expect(action.value is Actions.DidLoadItem<Entry>)
        #expect(action.debugDescription.contains("DidLoadItem<Entry>"))
        #expect(action.internalAction.animation == .default)
        #expect(action.internalAction.silent)
        #expect(result.observed.allSatisfy { $0 is Actions.DidLoadItem<Entry> })
        #expect(result.state.allEntries.byId == [Entry(1).id: Entry(1)])
    }

    @Test func whenActionHasDelay_PlainActionShouldBeDeliveredAfterDelay() async {
        let fixture = Fixture()
        fixture.store.dispatch(ActionGroup {
            Actions.DidLoadItem(item: Entry(1) as Entry?).with(delay: 0.5)
            Actions.DidUpdateItem(item: Entry?.none).with(delay: 0.5)
        })

        await sleep(for: 0.2)
        #expect(fixture.logger.actions.isEmpty)

        let success = await waitForCondition { fixture.store.state.allEntries.byId == [Entry(1).id: Entry(1)] }
        #expect(success)

        // Leave time for an unexpected second action
        await sleep(for: 0.2)
        #expect(fixture.logger.actions.count == 1)
        #expect(fixture.logger.actions.allSatisfy { $0.value is Actions.DidLoadItem<Entry> })
    }

    @Test func whenActionIsBinded_BindableAndGlobalReducersShouldReceivePlainAction() async {
        let fixture = Fixture()
        fixture.store.dispatch(Actions._OnContainerDidLoad(containerType: EntriesContainer.self, id: 1))
        fixture.store.dispatch(Actions._OnContainerDidLoad(containerType: EntriesContainer.self, id: 2))

        let result = await fixture.deliver(
            ActionGroup {
                Actions.DidLoadItem(item: Entry(1) as Entry?)
                Actions.DidUpdateItem(item: Entry?.none)
            }
            .binded(to: EntriesContainer.self, by: 1)
        )

        let binded = result.logged.compactMap { $0.value as? Actions._BindableAction<Int> }
        #expect(binded.count == 1)
        #expect(binded.allSatisfy { $0.value is Actions.DidLoadItem<Entry> })
        #expect(result.logged.filter { $0.value is Actions.DidLoadItem<Entry> }.count == 1)
        #expect(!result.logged.contains { $0.value is Actions.DidUpdateItem<Entry?> })
        #expect(result.state.bindedForm[1]?.lastEntryId == Entry(1).id)
        #expect(result.state.bindedForm[2]?.lastEntryId == nil)
        #expect(result.state.entriesForm.lastEntryId == Entry(1).id)
        #expect(result.state.allEntries.byId == [Entry(1).id: Entry(1)])
    }

    @Test func whenActionIsBindedTwice_OptionalPayloadShouldBeDeliveredLikePlainOne() async {
        func deliverBindedTwice(_ action: some Action) async -> (actions: [InternalAction], state: AppState) {
            let fixture = Fixture()
            fixture.store.dispatch(Actions._OnContainerDidLoad(containerType: EntriesContainer.self, id: 1))
            fixture.store.dispatch(Actions._OnContainerDidLoad(containerType: EntriesContainer.self, id: 2))
            let result = await fixture.deliver(
                action
                    .binded(to: EntriesContainer.self, by: 1)
                    .binded(to: EntriesContainer.self, by: 2)
            )
            return (result.logged.map(\.internalAction).filter { !($0.value is Actions._OnContainerDidLoad<Int>) }, result.state)
        }

        let optionalResult = await deliverBindedTwice(Actions.DidLoadItem(item: Entry(1) as Entry?))
        let plainResult = await deliverBindedTwice(Actions.DidLoadItem(item: Entry(1)))
        #expect(optionalResult.actions == plainResult.actions)
        #expect(optionalResult.state == plainResult.state)
        #expect(optionalResult.state.bindedForm[1]?.lastEntryId == Entry(1).id)
        #expect(optionalResult.state.allEntries.byId == [Entry(1).id: Entry(1)])

        let nilResult = await deliverBindedTwice(Actions.DidLoadItem(item: Entry?.none))
        #expect(nilResult.actions.isEmpty)
    }

    @Test func whenDispatchedToTestStore_HandWrittenReducerShouldReceivePlainNestedAction() async {
        let store = await TestStore(initial: AppState())
        await store.dispatch(Actions.DidLoadNestedItem(parentId: Parent.ID(value: 1), item: Entry(1) as Entry?))
        await store.dispatch(Actions.DidLoadNestedItem(parentId: Parent.ID(value: 2), item: Entry?.none))

        let allEntries = await store.state.allEntries
        #expect(allEntries.byId == [Entry(1).id: Entry(1)])
        #expect(allEntries.byParentId == [Parent.ID(value: 1): [Entry(1).id]])
    }

    // MARK: - Paginator

    /// The paginator counts the items it receives, so a full page with a `nil` in it looks like the last page,
    /// the same as when an app removes the `nil` before dispatching.
    @Test func whenFullPageHasNilItem_PaginatorShouldStopAtThatPage() async {
        let page: [Entry?] = [Entry(1), nil, Entry(3)]
        let store = await TestStore(initial: AppState())
        await store.dispatch(Actions.LoadPage(id: EntriesForm.flowId))
        await store.dispatch(Actions.DidLoadItems(items: page, id: EntriesForm.flowId))

        var paginator = await store.state.entriesForm.paginator
        #expect(paginator.elements == [Entry(1).id, Entry(3).id])
        #expect(paginator.page == .lastPage(1))
        #expect(!paginator.isLoading)

        let compactStore = await TestStore(initial: AppState())
        await compactStore.dispatch(Actions.LoadPage(id: EntriesForm.flowId))
        await compactStore.dispatch(Actions.DidLoadItems(items: page.compactMap { $0 }, id: EntriesForm.flowId))
        let compactPaginator = await compactStore.state.entriesForm.paginator
        #expect(paginator == compactPaginator)

        await store.dispatch(Actions.LoadPage(pageNumber: 2, id: EntriesForm.flowId))
        paginator = await store.state.entriesForm.paginator
        #expect(paginator.page == .lastPage(1))
        #expect(!paginator.isLoading)
    }
}

// MARK: - Cases
extension OptionalPayloadActionTests {
    struct ActionCase: Sendable, CustomTestStringConvertible {
        let optional: any Action
        let plain: (any Action)?

        var testDescription: String { "\(type(of: optional))" }

        static let withPayload: [ActionCase] = {
            let entry = Entry(1)
            let optional: Entry? = entry
            let parentId = Parent.ID(value: 1)
            let otherParentId = Parent.ID(value: 2)
            let id = "id"

            return [
                .init(optional: Actions.DidLoadItem(item: optional), plain: Actions.DidLoadItem(item: entry)),
                .init(optional: Actions.DidLoadItem(item: optional as Entry??), plain: Actions.DidLoadItem(item: entry)),
                .init(optional: Actions.DidLoadItem(item: optional, id: id), plain: Actions.DidLoadItem(item: entry, id: id)),
                .init(optional: Actions.DidUpdateItem(item: optional, id: id), plain: Actions.DidUpdateItem(item: entry, id: id)),
                .init(optional: Actions.DeleteItem(item: optional, id: id), plain: Actions.DeleteItem(item: entry, id: id)),
                .init(
                    optional: Actions.DidLoadItems(items: [optional, nil], id: id, shortDescription: false),
                    plain: Actions.DidLoadItems(items: [entry], id: id, shortDescription: false)
                ),
                .init(
                    optional: Actions.DidLoadItems(items: [Entry?.none], id: id),
                    plain: Actions.DidLoadItems(items: [Entry](), id: id)
                ),
                .init(
                    optional: Actions.DidLoadNestedItem(parentId: parentId, item: optional, id: id),
                    plain: Actions.DidLoadNestedItem(parentId: parentId, item: entry, id: id)
                ),
                .init(
                    optional: Actions.DidLoadNestedItems(parentId: parentId, items: [optional, nil], id: id, shortDescription: false),
                    plain: Actions.DidLoadNestedItems(parentId: parentId, items: [entry], id: id, shortDescription: false)
                ),
                .init(
                    optional: Actions.DidLoadNestedByParents(
                        dictionary: [parentId: [optional, nil], otherParentId: [nil]],
                        id: id,
                        shortDescription: false
                    ),
                    plain: Actions.DidLoadNestedByParents(
                        dictionary: [parentId: [entry], otherParentId: []],
                        id: id,
                        shortDescription: false
                    )
                ),
                .init(
                    optional: Actions.DidUpdateNestedItem(parentId: parentId, item: optional, id: id),
                    plain: Actions.DidUpdateNestedItem(parentId: parentId, item: entry, id: id)
                ),
                .init(
                    optional: Actions.DeleteNestedItem(parentId: parentId, item: optional, id: id),
                    plain: Actions.DeleteNestedItem(parentId: parentId, item: entry, id: id)
                ),
            ]
        }()

        static let withoutPayload: [ActionCase] = {
            let parentId = Parent.ID(value: 1)

            return [
                .init(optional: Actions.DidLoadItem(item: Entry?.none), plain: nil),
                .init(optional: Actions.DidUpdateItem(item: Entry?.none), plain: nil),
                .init(optional: Actions.DeleteItem(item: Entry?.none), plain: nil),
                .init(optional: Actions.DidLoadNestedItem(parentId: parentId, item: Entry?.none), plain: nil),
                .init(optional: Actions.DidUpdateNestedItem(parentId: parentId, item: Entry?.none), plain: nil),
                .init(optional: Actions.DeleteNestedItem(parentId: parentId, item: Entry?.none), plain: nil),
            ]
        }()
    }
}

// MARK: - Fixture
extension OptionalPayloadActionTests {
    struct Entry: Identifiable, Hashable {
        struct ID: Hashable {
            var value: Int
        }

        var id: ID

        init(_ value: Int) {
            id = .init(value: value)
        }
    }

    enum Parent {
        struct ID: Hashable {
            var value: Int
        }
    }

    struct CustomAction<M: Equatable & Sendable>: Action {
        var item: M
    }

    struct Marker: Action {}

    struct AppState: AppReducer {
        var allEntries = AllEntries()
        var entriesForm = EntriesForm()

        @BindableReducer(EntriesForm.self, bindedTo: EntriesContainer.self)
        var bindedForm
    }

    /// A hand-written storage that only knows the plain types.
    struct AllEntries: Reducible {
        var byId: [Entry.ID: Entry] = [:]
        var byParentId: [Parent.ID: [Entry.ID]] = [:]

        mutating func reduce(_ action: some Action) {
            switch action {
            case let action as Actions.DidLoadItem<Entry>:
                byId[action.item.id] = action.item

            case let action as Actions.DidLoadItems<Entry>:
                byId.insert(items: action.items)

            case let action as Actions.DidUpdateItem<Entry>:
                byId[action.item.id] = action.item

            case let action as Actions.DeleteItem<Entry>:
                byId[action.item.id] = nil

            case let action as Actions.DidLoadNestedItem<Parent.ID, Entry>:
                byId[action.item.id] = action.item
                byParentId[action.parentId, default: []].append(action.item.id)

            case let action as Actions.DidLoadNestedItems<Parent.ID, Entry>:
                byId.insert(items: action.items)
                byParentId[action.parentId] = action.items.map(\.id)

            case let action as Actions.DidLoadNestedByParents<Parent.ID, Entry>:
                for (parentId, items) in action.dictionary {
                    byId.insert(items: items)
                    byParentId[parentId] = items.map(\.id)
                }

            case let action as Actions.DidUpdateNestedItem<Parent.ID, Entry>:
                byId[action.item.id] = action.item

            case let action as Actions.DeleteNestedItem<Parent.ID, Entry>:
                byId[action.item.id] = nil
                byParentId[action.parentId]?.removeAll { $0 == action.item.id }

            default:
                break
            }
        }
    }

    struct EntriesForm: UDF.Form {
        static let flowId = "entries"

        var paginator = Paginator(Entry.self, flowId: flowId, perPage: 3)
        var lastEntryId: Entry.ID?
        var note: String? = "note"

        mutating func reduce(_ action: some Action) {
            if let action = action as? Actions.DidLoadItem<Entry> {
                lastEntryId = action.item.id
            }
        }
    }

    struct EntriesContainer: BindableContainer {
        typealias ContainerComponent = EntriesComponent

        let id: Int

        func scope(for state: AppState) -> Scope { state.bindedForm[id] }
        func map(store: EnvironmentStore<AppState>) -> ContainerComponent.Props { .init() }
    }

    struct EntriesComponent: Component {
        struct Props {}

        var props: Props
        var body: some View { EmptyView() }
    }

    final class ActionCollectorLogger: ActionLogger, @unchecked Sendable {
        var actionFilters: [ActionFilter] = [VerboseActionFilter()]
        var actionDescriptor: ActionDescriptor = StringDescribingActionDescriptor()

        private let lock = OSAllocatedUnfairLock(initialState: [LoggingAction]())

        var actions: [LoggingAction] {
            lock.withLock { $0 }
        }

        func log(_ action: LoggingAction, description: String) {
            lock.withLock { $0.append(action) }
        }
    }

    final class ActionCollectorMiddleware: Middleware<AppState>, @unchecked Sendable {
        struct Environment: Sendable {
            var collect: @Sendable (any Action, AppState) -> Void
        }

        var environment: Environment!

        static func buildLiveEnvironment(for store: some Store<AppState>) -> Environment {
            Environment(collect: { _, _ in })
        }

        static func buildTestEnvironment(for store: some Store<AppState>) -> Environment {
            Environment(collect: { _, _ in })
        }

        func reduce(_ action: some Action, for state: AppState) {
            environment.collect(action, state)
        }
    }

    struct Fixture {
        static let initialState = AppState()

        let logger = ActionCollectorLogger()
        let store: EnvironmentStore<AppState>
        private let observed = OSAllocatedUnfairLock(initialState: [(action: any Action, state: AppState)]())

        init() {
            store = EnvironmentStore(initial: Self.initialState, logger: logger)
            store.subscribe(
                ActionCollectorMiddleware.self,
                environment: .init(collect: { [observed] action, state in observed.withLock { $0.append((action, state)) } })
            )
        }

        /// Dispatches the action and returns what the logger, the middleware and the state received from it.
        func deliver(_ action: any Action) async -> (logged: [LoggingAction], observed: [any Action], state: AppState) {
            store.dispatch(action)
            store.dispatch(Marker())
            let success = await waitForCondition { observed.withLock { $0.last?.action is Marker } }
            #expect(success, "The store should process all dispatched actions")

            // `store.state` is updated on the main thread later than the middleware is called
            let received = observed.withLock { $0 }
            return (
                logger.actions.filter { !($0.value is Marker) },
                received.map(\.action).filter { !($0 is Marker) },
                received.last?.state ?? Self.initialState
            )
        }
    }
}
