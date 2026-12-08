//===--- BaseMiddleware.swift --------------------------------------===//
//
// This source file is part of the UDF open source project
//
// Copyright (c) 2024 You are launched
// Licensed under Apache License v2.0
//
// See https://opensource.org/licenses/Apache-2.0 for license information
//
//===----------------------------------------------------------------------===//

import Combine
import Foundation
import os

/// `_BaseMiddleware` is an open class that serves as the base for creating middleware components
/// in the UDF architecture. Middleware is responsible for handling side effects and can process actions
/// and perform asynchronous operations.
///
/// This class is generic over a `State` type that conforms to `AppReducer`.
open class _BaseMiddleware<State: AppReducer>: _Middleware, @unchecked Sendable {
    /// The store that this middleware interacts with. It holds the state of the application.
    public var store: any Store<State>

    /// The dispatch queue used to execute asynchronous operations.
    ///
    /// The store calls `reduce(_:for:)`, `observe(state:)` and `cancelAll()` on this queue, and the middleware releases
    /// the cancellation identifier of a finished effect on it. The order the cancellation docs describe (an identifier
    /// is free again before the middleware handles the reduction of the effect's result) holds only when the queue is
    /// serial, such as the default one.
    public var queue: DispatchQueue

    // MARK: - Initialization

    /// Initializes the middleware with a store and a queue.
    ///
    /// - Parameters:
    ///   - store: The store that holds the state of the application.
    ///   - queue: The dispatch queue for running asynchronous tasks.
    public required init(store: some Store<State>, queue: DispatchQueue) {
        self.store = store
        self.queue = queue
    }

    // MARK: - Middleware Status

    /// Returns the current status of the middleware. The default implementation always returns `.active`.
    ///
    /// - Parameter state: The current application state.
    /// - Returns: A `MiddlewareStatus` indicating whether the middleware is active or suspended.
    open func status(for state: State) -> MiddlewareStatus { .active }

    // MARK: - Type Aliases

    /// A closure type used for filtering dispatch actions based on the state and action output.
    ///
    /// - Parameters:
    ///   - state: The current application state.
    ///   - output: The output generated from the action.
    /// - Returns: A Boolean indicating whether the action should be dispatched.
    public typealias DispatchFilter<Output> = (_ state: State, _ output: Output) -> Bool

    /// A closure type used for mapping errors to actions.
    ///
    /// - Parameters:
    ///   - id: The unique identifier for the effect.
    ///   - error: The error that occurred.
    /// - Returns: An action representing the error.
    public typealias ErrorMapper<Id> = @Sendable (_ id: Id, _ error: Error) -> any Action

    /// The tasks and subscriptions of the registered effects, by cancellation identifier.
    ///
    /// An effect is registered from the moment `execute` or `run` accepts it until its registration is released (see
    /// those methods), so the dictionary also lists an effect that has finished while the store has not yet reduced its
    /// result. It omits an effect that `execute` or `run` is still setting up and that has no task or subscription yet.
    public var cancellations: [AnyHashable: CancellableTask] {
        cancellationsBox.withLockUnchecked { box in
            box.cancellations
        }
    }
    
    /// Synchronizes access to the middleware's mutable state.
    ///
    /// This property ensures that operations on the internal data such as reading/writing—are
    /// atomic across different physical threads, preventing data races and memory corruption.
    private let cancellationsBox = OSAllocatedUnfairLock(initialState: CancellationsBox())

    // MARK: - Cancellation

    /// Cancels an ongoing task identified by the specified cancellation ID.
    ///
    /// The cancellation identifier is free again as soon as this method returns, so an effect started right after it
    /// with the same identifier runs. The cancelled effect's later actions, `Actions.DidCancelEffect` among them, do not
    /// release the new effect's registration.
    ///
    /// The method also returns `true` in two cases where nothing is left to stop:
    /// - while `execute` or `run` is still setting the effect up: its task or subscription is cancelled as soon as it
    ///   exists;
    /// - after the effect has finished and dispatched its result, but before the store has reduced it: the result is
    ///   still reduced, and no `Actions.DidCancelEffect` follows.
    ///
    /// - Parameter cancellation: The unique identifier for the task to be canceled.
    /// - Returns: `true` if an effect was registered under the identifier and its registration was removed.
    @discardableResult
    open func cancel(by cancellation: some Hashable) -> Bool {
        let anyId = AnyHashable(cancellation)

        let removed = cancellationsBox.withLockUnchecked { box in
            box.removeEntry(forKey: anyId)
        }
        guard let removed else {
            return false
        }

        // Cancel outside the lock: cancelling a subscription calls its cancel handler synchronously.
        // An entry whose effect is still being set up has no cancellable yet; `execute` cancels it once it is attached.
        removed.cancellable?.cancel()
        return true
    }

    /// Cancels all ongoing tasks tracked in the `cancellations` dictionary.
    open func cancelAll() {
        let keys = cancellationsBox.withLockUnchecked { box in
            box.keys
        }
        for key in keys {
            cancel(by: key)
        }
    }

    // MARK: - Combine

    /// Executes a pure effect and dispatches actions to the store, allowing for cancellation and mapping of actions.
    ///
    /// This method listens to a given `PureEffect` and dispatches actions to the store. It manages the effect lifecycle by allowing
    /// cancellation using an identifier. The effect is subscribed to on the specified `queue`, and upon completion, success, or
    /// cancellation,
    /// the appropriate actions are dispatched to the store.
    ///
    /// This method:
    /// - Subscribes to the effect on the specified `queue`.
    /// - Handles cancellation using the `cancellation` identifier.
    /// - Dispatches actions to the store based on the effect's output.
    ///
    ///
    /// - Parameters:
    ///   - effect: The effect to execute.
    ///   - cancellation: The identifier used to deduplicate and cancel the subscription.
    ///   - mapAction: Transforms emitted actions and cancellation actions before dispatch. Defaults to `{ $0 }`.
    ///   - fileName: The calling file recorded with dispatched actions. Defaults to `#file`.
    ///   - functionName: The calling function recorded with dispatched actions. Defaults to `#function`.
    ///   - lineNumber: The calling line recorded with dispatched actions. Defaults to `#line`.
    ///
    /// - Note: This method uses Combine's `sink` and `handleEvents` to manage the effect's lifecycle, including cancellation and
    /// completion.
    /// - Important: An active subscription with the same cancellation identifier prevents a second subscription. A
    ///   subscription stays active until it has completed and the store has reduced every action it dispatched, or until
    ///   it is cancelled with `cancel(by:)`. This assumes a serial `queue` (see ``queue``). An action with an immediate
    ///   part and delayed parts counts as reduced once its immediate part is; an action made only of delayed parts, once
    ///   the part with the shortest delay is.
    open func execute<E>(
        _ effect: E,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) where E: PureEffect, E.Output == any Action, E.Failure == Never {
        execute(
            effect,
            cancellation: cancellation,
            waitBehavior: .onStart,
            mapAction: mapAction,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    /// Executes a pure effect after assigning compatible middleware dependencies.
    ///
    /// The effect opts into dependency injection by also conforming to `EnvironmentEffect`. If the middleware has no compatible
    /// environment, the effect retains its existing environment. Action mapping, cancellation, and source metadata behave as in
    /// the pure-effect overload of `execute`.
    open func execute<E: PureEffect & EnvironmentEffect>(
        _ effect: E,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) where E.Output == any Action, E.Failure == Never {
        execute(
            effect.withEnvironment(from: self),
            cancellation: cancellation,
            waitBehavior: .onStart,
            mapAction: mapAction,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    /// Executes an effect that conforms to both `PureEffect` and `ErasableToEffect` and dispatches actions to the store.
    ///
    /// This method serves as an overload of the `execute` method for effects that can be erased to a more generic effect type. It converts
    /// the given effect to an `Effectable` using the `asEffectable` method before executing it.
    ///
    /// This method:
    /// - Obtains the action publisher from the effect's `asEffectable` property.
    /// - Subscribes to the converted publisher on the specified `queue`.
    /// - Maps emitted actions before dispatching them to the store.
    /// - Handles cancellation using the `cancellation` identifier.
    ///
    /// - Parameters:
    ///   - effect: The effect to execute, which conforms to both `PureEffect` and `ErasableToEffect`.
    ///   - cancellation: The identifier used to deduplicate and cancel the subscription.
    ///   - mapAction: Transforms emitted actions and cancellation actions before dispatch. Defaults to `{ $0 }`.
    ///   - fileName: The calling file recorded with dispatched actions. Defaults to `#file`.
    ///   - functionName: The calling function recorded with dispatched actions. Defaults to `#function`.
    ///   - lineNumber: The calling line recorded with dispatched actions. Defaults to `#line`.
    ///
    /// - Note: This method uses Combine's `sink` and `handleEvents` to manage the effect's lifecycle, including cancellation and
    /// completion.
    /// - Important: An active subscription with the same cancellation identifier prevents a second subscription. A
    ///   subscription stays active until it has completed and the store has reduced every action it dispatched, or until
    ///   it is cancelled with `cancel(by:)`. This assumes a serial `queue` (see ``queue``). An action with an immediate
    ///   part and delayed parts counts as reduced once its immediate part is; an action made only of delayed parts, once
    ///   the part with the shortest delay is.
    open func execute(
        _ effect: some PureEffect & ErasableToEffect,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) {
        execute(
            effect.asEffectable,
            cancellation: cancellation,
            mapAction: mapAction,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    /// Assigns compatible middleware dependencies before converting an effect to its action publisher.
    ///
    /// The effect opts into dependency injection by also conforming to `EnvironmentEffect`. If the middleware has no compatible
    /// environment, the effect retains its existing environment. Dependencies are configured before evaluating `asEffectable`.
    open func execute(
        _ effect: some PureEffect & ErasableToEffect & EnvironmentEffect,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) {
        execute(
            effect.withEnvironment(from: self).asEffectable,
            cancellation: cancellation,
            mapAction: mapAction,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    /// Runs a pure effect and dispatches the actions accepted by a state-based filter, allowing for cancellation and action mapping.
    ///
    /// This method checks each output against a fresh application state snapshot before dispatch. The required `dispatchFilter`
    /// receives the state and original action, and returns whether that action should proceed to `mapAction` and the store.
    /// The subscription remains active until the publisher completes or is cancelled.
    ///
    /// This method:
    /// - Subscribes to the effect on the specified `queue`.
    /// - Reads a fresh state snapshot for each output and evaluates `dispatchFilter` before mapping the action.
    /// - Maps accepted actions before dispatching them to the store.
    /// - Handles cancellation using the `cancellation` identifier.
    /// - Maps cancellation actions before dispatching them, bypassing `dispatchFilter`.
    ///
    /// - Parameters:
    ///   - effect: The effect whose output is `any Action` and whose failure type is `Never`.
    ///   - cancellation: The identifier used to deduplicate and cancel the subscription.
    ///   - mapAction: Transforms accepted outputs and cancellation actions before dispatch. Defaults to `{ $0 }`.
    ///   - dispatchFilter: A required predicate receiving a fresh state snapshot and the original output action.
    ///     Return `true` to map and dispatch the action, or `false` to discard it.
    ///   - fileName: The calling file recorded with dispatched actions. Defaults to `#file`.
    ///   - functionName: The calling function recorded with dispatched actions. Defaults to `#function`.
    ///   - lineNumber: The calling line recorded with dispatched actions. Defaults to `#line`.
    ///
    /// - Note: A trailing closure with `(state, action)` parameters supplies `dispatchFilter`. When supplying both closures,
    ///   use the explicit `mapAction:` and `dispatchFilter:` argument labels.
    /// - Important: An active subscription with the same cancellation identifier prevents a second subscription. A
    ///   subscription stays active until it has completed and the store has reduced every action it dispatched, or until
    ///   it is cancelled with `cancel(by:)`. This assumes a serial `queue` (see ``queue``). An action with an immediate
    ///   part and delayed parts counts as reduced once its immediate part is; an action made only of delayed parts, once
    ///   the part with the shortest delay is.
    open func run<E>(
        _ effect: E,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        dispatchFilter: @escaping DispatchFilter<any Action>,
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) where E: PureEffect, E.Output == any Action, E.Failure == Never {
        execute(
            effect,
            cancellation: cancellation,
            waitBehavior: .onDispatchAction,
            mapAction: mapAction,
            dispatchFilter: dispatchFilter,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    /// Runs a pure effect with compatible middleware dependencies and a state-based dispatch filter.
    ///
    /// The effect opts into dependency injection by also conforming to `EnvironmentEffect`. If the middleware has no compatible
    /// environment, the effect retains its existing environment. The filter receives each original action and a fresh state
    /// snapshot before action mapping, as in the pure-effect overload of `run`.
    open func run<E>(
        _ effect: E,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        dispatchFilter: @escaping DispatchFilter<any Action>,
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) where E: PureEffect & EnvironmentEffect, E.Output == any Action, E.Failure == Never {
        execute(
            effect.withEnvironment(from: self),
            cancellation: cancellation,
            waitBehavior: .onDispatchAction,
            mapAction: mapAction,
            dispatchFilter: dispatchFilter,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    /// Runs a pure effect and dispatches its emitted actions to the store, allowing for cancellation and action mapping.
    ///
    /// This method forwards each output through `mapAction`.
    ///
    /// This method:
    /// - Subscribes to the effect on the specified `queue`.
    /// - Maps each emitted action before dispatching it to the store.
    /// - Handles cancellation using the `cancellation` identifier.
    /// - Maps cancellation actions before dispatching them to the store.
    ///
    /// - Parameters:
    ///   - effect: The effect whose output is `any Action` and whose failure type is `Never`.
    ///   - cancellation: The identifier used to deduplicate and cancel the subscription.
    ///   - mapAction: Transforms emitted actions and cancellation actions before dispatch. Defaults to `{ $0 }`.
    ///   - fileName: The calling file recorded with dispatched actions. Defaults to `#file`.
    ///   - functionName: The calling function recorded with dispatched actions. Defaults to `#function`.
    ///   - lineNumber: The calling line recorded with dispatched actions. Defaults to `#line`.
    ///
    /// - Note: A trailing closure receiving one action supplies `mapAction` and must return the action to dispatch.
    /// - Important: An active subscription with the same cancellation identifier prevents a second subscription. A
    ///   subscription stays active until it has completed and the store has reduced every action it dispatched, or until
    ///   it is cancelled with `cancel(by:)`. This assumes a serial `queue` (see ``queue``). An action with an immediate
    ///   part and delayed parts counts as reduced once its immediate part is; an action made only of delayed parts, once
    ///   the part with the shortest delay is.
    open func run<E>(
        _ effect: E,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) where E: PureEffect, E.Output == any Action, E.Failure == Never {
        execute(
            effect,
            cancellation: cancellation,
            waitBehavior: .onDispatchAction,
            mapAction: mapAction,
            dispatchFilter: nil,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }
    
    /// Runs a pure effect after assigning compatible middleware dependencies.
    ///
    /// The effect opts into dependency injection by also conforming to `EnvironmentEffect`. If the middleware has no compatible
    /// environment, the effect retains its existing environment. Action mapping, cancellation, and source metadata behave as in
    /// the pure-effect overload of `run`.
    open func run<E>(
        _ effect: E,
        cancellation: some Hashable,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) where E: PureEffect & EnvironmentEffect, E.Output == any Action, E.Failure == Never {
        execute(
            effect.withEnvironment(from: self),
            cancellation: cancellation,
            waitBehavior: .onDispatchAction,
            mapAction: mapAction,
            dispatchFilter: nil,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    // MARK: - Concurrency
    /// Executes an asynchronous task with support for cancellation and error handling.
    ///
    /// This method allows for the execution of an asynchronous task. It wraps the task in a `ConcurrencyBlockEffect` to support
    /// cancellation, error mapping, and action mapping.
    ///
    /// This method:
    /// - Starts the asynchronous task with the supplied `flowId`.
    /// - Maps the task's result and cancellation actions using `mapAction`.
    /// - Converts task errors into actions using `mapError`.
    /// - Handles cancellation using the `cancellation` identifier.
    ///
    /// - Parameters:
    ///   - flowId: The flow identifier passed to the task and used when mapping errors.
    ///   - cancellation: The identifier used to deduplicate and cancel the task.
    ///   - mapAction: Transforms result actions and cancellation actions before dispatch. Defaults to `{ $0 }`.
    ///   - mapError: Converts an error and the flow identifier into an action. Defaults to `Actions.Error` using the error's
    ///     localized description and the flow identifier.
    ///   - fileName: The calling file recorded with dispatched actions. Defaults to `#file`.
    ///   - functionName: The calling function recorded with dispatched actions. Defaults to `#function`.
    ///   - lineNumber: The calling line recorded with dispatched actions. Defaults to `#line`.
    ///   - task: The asynchronous closure that receives the flow identifier and returns an action.
    ///
    /// - Note: This method makes use of the `execute` method that handles `ConcurrencyBlockEffect` objects.
    /// - Important: An active task with the same cancellation identifier prevents a second task. A task stays active until
    ///   the store has reduced the action it dispatches, or until it is cancelled with `cancel(by:)`. This assumes a
    ///   serial `queue` (see ``queue``). An action with an immediate part and delayed parts counts as reduced once its
    ///   immediate part is; an action made only of delayed parts, once the part with the shortest delay is.
    open func execute(
        flowId: AnyHashable,
        cancellation: some Hashable & Sendable,
        mapAction: @escaping @Sendable (any Action) -> any Action = { $0 },
        mapError: @escaping ErrorMapper<AnyHashable> = { flowId, error in Actions.Error(error: error.localizedDescription, id: flowId) },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line,
        _ task: @escaping @Sendable (AnyHashable) async throws -> any Action
    ) {
        execute(
            effect: ConcurrencyBlockEffect(
                block: task,
                fileName: fileName,
                functionName: functionName,
                lineNumber: lineNumber
            ),
            flowId: flowId,
            cancellation: cancellation,
            mapAction: mapAction,
            mapError: mapError,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        )
    }

    /// Executes a `ConcurrencyEffect` with support for cancellation and error handling.
    ///
    /// This method starts a new asynchronous task, invoking the provided `ConcurrencyEffect`'s `task()` method. It supports cancellation,
    /// mapping of the resulting action, and error handling.
    ///
    /// This method:
    /// - Executes the `ConcurrencyEffect`'s asynchronous `task()` method.
    /// - Maps the task's result and cancellation actions before dispatch.
    /// - Converts task errors into actions using `mapError`.
    /// - Handles cancellation and removes the task's registration once the store has reduced the action it dispatches.
    ///
    /// - Parameters:
    ///   - effect: The concurrency effect to execute.
    ///   - flowId: The flow identifier passed to the task and used when mapping errors.
    ///   - cancellation: The identifier used to deduplicate and cancel the task.
    ///   - mapAction: Transforms result actions and cancellation actions before dispatch. Defaults to `{ $0 }`.
    ///   - mapError: Converts an error and the flow identifier into an action. Defaults to `Actions.Error` using the error's
    ///     localized description and the flow identifier.
    ///   - fileName: The calling file recorded with dispatched actions. Defaults to `#file`.
    ///   - functionName: The calling function recorded with dispatched actions. Defaults to `#function`.
    ///   - lineNumber: The calling line recorded with dispatched actions. Defaults to `#line`.
    ///
    /// - Important: An active task with the same cancellation identifier prevents a second task. A task stays active until
    ///   the store has reduced the action it dispatches, or until it is cancelled with `cancel(by:)`. This assumes a
    ///   serial `queue` (see ``queue``). An action with an immediate part and delayed parts counts as reduced once its
    ///   immediate part is; an action made only of delayed parts, once the part with the shortest delay is.
    open func execute(
        effect: some ConcurrencyEffect,
        flowId: AnyHashable,
        cancellation: some Hashable & Sendable,
        mapAction: @escaping @Sendable (any Action) -> any Action = { $0 },
        mapError: @escaping ErrorMapper<AnyHashable> = { flowId, error in Actions.Error(error: error.localizedDescription, id: flowId) },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) {
        let anyCancellationId = AnyHashable(cancellation)

        // Prevent running the effect if an effect with the same cancellation ID is already in progress, and take the ID
        // in the same lock section, before the task exists.
        let token = cancellationsBox.withLockUnchecked { box in
            box.insertEntryIfAbsent(forKey: anyCancellationId)
        }
        guard let token else {
            return
        }

        // Capture file name, function name, and line number for debugging and logging purposes
        let filePosition: FileFunctionLineDescription = (fileName: fileName, functionName: functionName, lineNumber: lineNumber)
        TestGroup.instance(for: store).enter()

        // The ID is released once the store has reduced the action the task dispatches.
        let release = makeRelease(forKey: anyCancellationId, token: token)

        // Start the task
        let task = Task { @Sendable [weak self] in
            do {
                // Execute the effect's task, passing flowId
                let action = try await effect.task(flowId: flowId)

                // Check if the task was cancelled and dispatch appropriate actions
                if Task.isCancelled {
                    self?.dispatch(action: mapAction(Actions.DidCancelEffect(by: cancellation)), filePosition: filePosition, release: release)
                } else {
                    self?.dispatch(action: mapAction(action), filePosition: filePosition, release: release)
                }

            } catch {
                // Handle errors and task cancellation
                if error is CancellationError {
                    self?.dispatch(action: mapAction(Actions.DidCancelEffect(by: cancellation)), filePosition: filePosition, release: release)
                } else if !Task.isCancelled {
                    self?.dispatch(action: mapError(flowId, error), filePosition: filePosition, release: release)
                } else {
                    // Nothing is dispatched, so nothing will release the ID after a reduce.
                    self?.cancellationsBox.withLockUnchecked { box in
                        box.removeEntry(forKey: anyCancellationId, token: token)
                    }
                }
            }
        }

        // Attach the task to its entry for future cancellation
        attach(task, forKey: anyCancellationId, token: token)
    }
    
    /// Executes a concurrency effect after assigning compatible middleware dependencies.
    ///
    /// The effect opts into dependency injection by also conforming to `EnvironmentEffect`. If the middleware has no compatible
    /// environment, the effect retains its existing environment. Action mapping, error mapping, cancellation, and source metadata
    /// behave as in the concurrency-effect overload of `execute`.
    open func execute(
        effect: some ConcurrencyEffect & EnvironmentEffect,
        flowId: AnyHashable,
        cancellation: some Hashable & Sendable,
        mapAction: @escaping @Sendable (any Action) -> any Action = { $0 },
        mapError: @escaping ErrorMapper<AnyHashable> = { flowId, error in Actions.Error(error: error.localizedDescription, id: flowId) },
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) {
        execute(
            flowId: flowId,
            cancellation: cancellation,
            mapAction: mapAction,
            mapError: mapError,
            fileName: fileName,
            functionName: functionName,
            lineNumber: lineNumber
        ) { flowId in
            try await effect.withEnvironment(from: self).task(flowId: flowId)
        }
    }
    
    /// A container for the middleware's mutable state, designed to be managed by a synchronization mechanism
    /// 
    /// This class enables the safe retrieval and cancellation of tasks across different threads,
    /// ensuring that internal storage is modified only through the established lock.
    ///
    /// Each running effect owns one entry under its cancellation identifier. The entry carries a token that is unique
    /// within the middleware, so a late removal by an effect that was cancelled and replaced never removes the entry of
    /// the effect that replaced it.
    private class CancellationsBox: @unchecked Sendable {
        /// The registration of one effect under its cancellation identifier.
        struct Entry {
            /// Identifies this registration among all registrations of the middleware.
            let token: UInt64

            /// The task or subscription; `nil` while `execute` is still creating it.
            var cancellable: CancellableTask?

            /// Combine effects: values dispatched to the store and not yet reduced.
            var pendingValues = 0

            /// Combine effects: whether the publisher has completed.
            var isCompleted = false
        }

        private var entries: [AnyHashable: Entry] = [:]
        private var lastToken: UInt64 = 0

        /// The tasks and subscriptions of the registered effects whose cancellable is already attached.
        var cancellations: [AnyHashable: CancellableTask] {
            entries.compactMapValues(\.cancellable)
        }

        /// The identifiers of all registered effects.
        var keys: [AnyHashable] {
            Array(entries.keys)
        }

        /// Registers a new effect under the identifier unless one is registered already.
        ///
        /// - Parameter key: The cancellation identifier of the effect.
        /// - Returns: The token of the new entry, or `nil` if the identifier is taken.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func insertEntryIfAbsent(forKey key: AnyHashable) -> UInt64? {
            guard entries[key] == nil else {
                return nil
            }

            lastToken &+= 1
            entries[key] = Entry(token: lastToken)
            return lastToken
        }

        /// Attaches the task or subscription to the entry with the token.
        ///
        /// - Returns: `false` if that entry is gone (cancelled or finished meanwhile); the caller then cancels the
        ///   cancellable.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func attach(_ cancellable: CancellableTask, forKey key: AnyHashable, token: UInt64) -> Bool {
            guard entries[key]?.token == token else {
                return false
            }

            entries[key]?.cancellable = cancellable
            return true
        }

        /// Whether the entry with the token is still registered.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func containsEntry(forKey key: AnyHashable, token: UInt64) -> Bool {
            entries[key]?.token == token
        }

        /// Removes the entry registered under the identifier, whichever effect owns it (explicit cancel).
        ///
        /// - Returns: The removed entry, so its cancellable can be cancelled outside the lock.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func removeEntry(forKey key: AnyHashable) -> Entry? {
            entries.removeValue(forKey: key)
        }

        /// Removes the entry only if it still carries the token.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func removeEntry(forKey key: AnyHashable, token: UInt64) {
            if entries[key]?.token == token {
                entries.removeValue(forKey: key)
            }
        }

        /// Counts a value about to be dispatched by the Combine effect with the token.
        ///
        /// - Returns: `false` if the entry is gone; the value is then not dispatched.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func retainValue(forKey key: AnyHashable, token: UInt64) -> Bool {
            guard entries[key]?.token == token else {
                return false
            }

            entries[key]?.pendingValues += 1
            return true
        }

        /// Marks one dispatched value of the Combine effect as reduced; removes the entry when the publisher has
        /// completed and no value is pending.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func releaseValue(forKey key: AnyHashable, token: UInt64) {
            guard var entry = entries[key], entry.token == token else {
                return
            }

            entry.pendingValues = max(0, entry.pendingValues - 1)
            update(entry, forKey: key)
        }

        /// Marks the Combine effect's publisher as completed; removes the entry when no value is pending.
        ///
        /// - Important: Call this method while holding the middleware's cancellation lock.
        func complete(forKey key: AnyHashable, token: UInt64) {
            guard var entry = entries[key], entry.token == token else {
                return
            }

            entry.isCompleted = true
            update(entry, forKey: key)
        }

        private func update(_ entry: Entry, forKey key: AnyHashable) {
            if entry.isCompleted, entry.pendingValues == 0 {
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
        }
    }
}


private extension _BaseMiddleware {
    /// Controls when a Combine effect registers pending work with `TestGroup` for `TestStore.wait()`.
    /// This policy affects test synchronization only; it does not change the publisher's output or scheduling.
    enum EffectWaitBehavior {
        /// Registers pending work before subscribing, so tests wait for work that has not emitted an action yet.
        /// Use for finite effects such as network requests.
        case onStart

        /// Registers pending work for each action queued for dispatch, allowing tests to wait for action processing
        /// without waiting for future emissions or for the subscription to finish.
        /// Use for ongoing effects such as timers and notification streams.
        case onDispatchAction
    }
    
    /// Dispatches an action to the application store on the middleware's queue.
    ///
    /// This method queues the supplied action for dispatch and attaches the original call's source location.
    ///
    /// This method:
    /// - Queues the action on the middleware's execution queue.
    /// - Forwards the action with its file, function, and line information.
    ///
    /// - Parameters:
    ///   - action: The already-mapped action to dispatch.
    ///   - filePosition: The source location attached to the dispatched action.
    ///   - release: Releases the effect's cancellation registration. The store calls it on its actor once the action is
    ///     reduced; a store that is not the library's own store gets the action plain, and the release runs at once.
    func dispatch(action: any Action, filePosition: FileFunctionLineDescription, release: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                return
            }

            // The check keys on the concrete `InternalStore`: a store that wraps it must forward the release, or the
            // release falls back to running right after dispatch, the timing before the result is reduced.
            if let release, self.store is InternalStore<State> {
                var internalAction = (action as? InternalAction) ?? InternalAction(
                    action,
                    fileName: filePosition.fileName,
                    functionName: filePosition.functionName,
                    lineNumber: filePosition.lineNumber
                )
                internalAction.release = release
                self.store.dispatch(
                    internalAction,
                    fileName: filePosition.fileName,
                    functionName: filePosition.functionName,
                    lineNumber: filePosition.lineNumber
                )
            } else {
                self.store.dispatch(
                    action,
                    fileName: filePosition.fileName,
                    functionName: filePosition.functionName,
                    lineNumber: filePosition.lineNumber
                )
                release?()
            }
            TestGroup.instance(for: self.store).leave()
        }
    }

    /// Makes the release of a concurrency effect's registration: it removes the entry with the token on the
    /// middleware's queue, and `TestStore.wait()` covers it.
    func makeRelease(forKey key: AnyHashable, token: UInt64) -> @Sendable () -> Void {
        makeRelease { box in
            box.removeEntry(forKey: key, token: token)
        }
    }

    /// Makes the release of one value of a Combine effect: it counts the value as reduced on the middleware's queue,
    /// and `TestStore.wait()` covers it.
    func makeValueRelease(forKey key: AnyHashable, token: UInt64) -> @Sendable () -> Void {
        makeRelease { box in
            box.releaseValue(forKey: key, token: token)
        }
    }

    private func makeRelease(_ body: @escaping @Sendable (CancellationsBox) -> Void) -> @Sendable () -> Void {
        { [weak self] in
            guard let self else {
                return
            }

            let testGroup = TestGroup.instance(for: self.store)
            testGroup.enter()
            self.queue.async {
                self.cancellationsBox.withLockUnchecked { box in
                    body(box)
                }
                testGroup.leave()
            }
        }
    }

    /// Attaches the task or subscription to the entry with the token, or cancels it at once if the entry was cancelled
    /// (or has finished) while the effect was being set up.
    func attach(_ cancellable: CancellableTask, forKey key: AnyHashable, token: UInt64) {
        let isAttached = cancellationsBox.withLockUnchecked { box in
            box.attach(cancellable, forKey: key, token: token)
        }
        if !isAttached {
            cancellable.cancel()
        }
    }
    
    /// Executes a pure effect through the shared subscription pipeline, allowing for cancellation, mapping, and optional state filtering.
    ///
    /// This method subscribes to the supplied action publisher and forwards accepted outputs to the store. When a filter is supplied,
    /// each output is checked against a fresh state snapshot before mapping. Callers configure environment dependencies and effect
    /// conversion before invoking this method.
    ///
    /// This method:
    /// - Subscribes to the effect on the specified `queue`.
    /// - Reads state and evaluates the original action when `dispatchFilter` is provided.
    /// - Maps accepted outputs and forwards them to the dispatch helper.
    /// - Handles cancellation and dispatches a mapped `Actions.DidCancelEffect` action.
    /// - Removes the subscription's registration when it is cancelled, or when it has completed and every action it
    ///   dispatched has been reduced.
    ///
    /// - Parameters:
    ///   - effect: The action-producing publisher to subscribe to. Its failure type must be `Never`.
    ///   - cancellation: The identifier used to deduplicate and cancel the subscription.
    ///   - waitBehavior: Controls when the test synchronization group is entered: `.onStart` before subscribing to the publisher, or
    ///     `.onDispatchAction` before dispatching each accepted action to the store.
    ///   - mapAction: Transforms accepted outputs and cancellation actions before dispatch. Defaults to `{ $0 }`.
    ///   - dispatchFilter: An optional predicate applied to a fresh state snapshot and the original output action.
    ///     Defaults to `nil`, which skips state reads.
    ///   - fileName: The calling file recorded with dispatched actions. Defaults to `#file`.
    ///   - functionName: The calling function recorded with dispatched actions. Defaults to `#function`.
    ///   - lineNumber: The calling line recorded with dispatched actions. Defaults to `#line`.
    ///
    /// - Important: An active subscription with the same cancellation identifier prevents a second subscription. A
    ///   subscription stays active until it has completed and the store has reduced every action it dispatched, or until
    ///   it is cancelled with `cancel(by:)`. This assumes a serial `queue` (see ``queue``). An action with an immediate
    ///   part and delayed parts counts as reduced once its immediate part is; an action made only of delayed parts, once
    ///   the part with the shortest delay is.
    func execute<E>(
        _ effect: E,
        cancellation: some Hashable,
        waitBehavior: EffectWaitBehavior,
        mapAction: @escaping (any Action) -> any Action = { $0 },
        dispatchFilter: DispatchFilter<any Action>? = nil,
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) where E: PureEffect, E.Output == any Action, E.Failure == Never {
        let anyId = AnyHashable(cancellation)
        
        // Prevent running the effect if an effect with the same ID is already in progress, and take the ID in the same
        // lock section, before the subscription exists.
        let token = cancellationsBox.withLockUnchecked { box in
            box.insertEntryIfAbsent(forKey: anyId)
        }
        guard let token else {
            return
        }
        
        // Capture file name, function name, and line number for debugging and logging purposes
        let filePosition = fileFunctionLine(effect, fileName: fileName, functionName: functionName, lineNumber: lineNumber)
        let testGroup = TestGroup.instance(for: store)
        if case .onStart = waitBehavior {
            testGroup.enter()
        }
        
        // Subscribe to the effect and store the cancellation token
        let cancellable = effect
            .subscribe(on: queue)
            .receive(on: queue)
            .handleEvents(receiveCancel: { [weak self] in
                // Handle cancellation: Remove this subscription's entry (an explicit cancel has removed it already) and
                // dispatch cancellation action
                self?.cancellationsBox.withLockUnchecked { box in
                    box.removeEntry(forKey: anyId, token: token)
                }
                self?.dispatch(action: mapAction(Actions.DidCancelEffect(by: cancellation)), filePosition: filePosition)
            })
            .flatMap { [weak self] action -> AnyPublisher<any Action, Never> in
                guard let dispatchFilter else {
                    return Just(action).eraseToAnyPublisher()
                }
                
                guard let self else {
                    return Empty<any Action, Never>(completeImmediately: true)
                        .eraseToAnyPublisher()
                }
                
                return Publishers.IsolatedState(from: self.store)
                    .filter { [weak self] state in
                        self?.cancellationsBox.withLockUnchecked { box in
                            box.containsEntry(forKey: anyId, token: token)
                        } == true && dispatchFilter(state, action)
                    }
                    .map { _ in action }
                    .eraseToAnyPublisher()
            }
            .sink(receiveCompletion: { [weak self] _ in
                // Handle completion: the entry goes once every dispatched value is reduced
                self?.cancellationsBox.withLockUnchecked { box in
                    box.complete(forKey: anyId, token: token)
                }
                
                if case .onDispatchAction = waitBehavior {
                    testGroup.leave()
                }
                
            }, receiveValue: { [weak self] action in
                // Dispatch the mapped action if the effect is still active; the value keeps the entry until it is reduced
                let isActive = self?.cancellationsBox.withLockUnchecked { box in
                    box.retainValue(forKey: anyId, token: token)
                } == true
                if let self, isActive {
                    if case .onDispatchAction = waitBehavior {
                        testGroup.enter()
                    }
                    self.dispatch(
                        action: mapAction(action),
                        filePosition: filePosition,
                        release: self.makeValueRelease(forKey: anyId, token: token)
                    )
                } else if case .onStart = waitBehavior {
                    testGroup.leave()
                }
            })
        attach(cancellable, forKey: anyId, token: token)
    }
}
