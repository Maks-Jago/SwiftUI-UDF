//===--- Common.swift --------------------------------------------===//
//
// This source file is part of the UDF open source project
//
// Copyright (c) 2024 You are launched
// Licensed under Apache License v2.0
//
// See https://opensource.org/licenses/Apache-2.0 for license information
//
//===----------------------------------------------------------------------===//

import Foundation

/// A utility function that provides access to the global `EnvironmentStore` of a specific state type.
///
/// - Parameters:
///   - stateType: The type of the state that conforms to `AppReducer`.
///   - useBlock: A closure that takes the global `EnvironmentStore` for the given state type as an argument.
public func useStore<State: AppReducer>(_ stateType: State.Type, _ useBlock: @escaping (_ store: EnvironmentStore<State>) -> Void) {
    useBlock(EnvironmentStore<State>.global)
}

/// Executes an asynchronous block in a synchronous manner by blocking the executing thread using a semaphore.
///
/// This function allows you to run asynchronous code in a synchronous context,
/// such as when you need to bridge between asynchronous and synchronous APIs.
///
/// The wait has a limit, so a block that needs the waiting thread cannot hang the app. The block therefore runs on the
/// queue that also reduces the actions: an action dispatched after this call is reduced after the block, also when the
/// block takes longer than the wait.
///
/// - Parameters:
///   - queue: The queue of the store that the block works with.
///   - block: An async block to execute.
func executeSynchronously(on queue: StoreQueue, _ block: @escaping @Sendable () async -> Void) {
    let semaphore = DispatchSemaphore(value: 0)
    queue.addOperation(StoreOperation(priority: .userInteractive, deiinitBlock: nil) {
        await block()
        semaphore.signal()
    })
    _ = semaphore.wait(timeout: .now() + 0.2)
}
