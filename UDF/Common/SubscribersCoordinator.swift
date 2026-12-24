//===--- SubscribersCoordinator.swift -----------------------------===//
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
import os
import SwiftUI

/// A type alias representing a subscriber that listens to state changes in the `AppReducer`.
/// - Parameters:
///   - oldState: The previous state before the change.
///   - newState: The new state after the change.
///   - animation: An optional animation that can be applied to the state change.
typealias StateSubscriber<State: AppReducer> = @Sendable (
    _ oldState: State,
    _ newState: State,
    _ animation: Animation?
) -> Void

/// Coordinates subscribers that respond to state changes.
///
/// Registration is synchronous: a container reads the state and subscribes in one turn of the main thread, so no change
/// can come between the two.
final class SubscribersCoordinator<T>: Sendable {
    /// A dictionary of subscribers, stored by unique keys.
    private let subscribers = OSAllocatedUnfairLock<[String: T]>(uncheckedState: [:])

    /// Adds a subscriber to the coordinator.
    ///
    /// - Parameters:
    ///   - subscriber: The subscriber to be added.
    ///   - key: An optional key to identify the subscriber. If not provided, a new UUID string is used.
    /// - Returns: The key associated with the added subscriber.
    @discardableResult
    func add(subscriber: T, for key: String = UUID().uuidString) -> String {
        subscribers.withLockUnchecked { $0[key] = subscriber }
        return key
    }

    /// Removes a subscriber for the given key.
    ///
    /// - Parameter key: The key identifying the subscriber to be removed.
    func removeSubscriber(forKey key: String) {
        // The subscriber is released outside the lock: its deinit may remove another subscriber.
        _ = subscribers.withLockUnchecked { $0.removeValue(forKey: key) }
    }

    /// Retrieves all the subscribers currently stored in the coordinator.
    ///
    /// - Returns: A collection of all subscribers.
    func allSubscibers() -> [Dictionary<String, T>.Value] {
        subscribers.withLockUnchecked { Array($0.values) }
    }
}
