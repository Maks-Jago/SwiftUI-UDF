//===--- _OptionalPayloadAction.swift -------------------------------------===//
//
// This source file is part of the UDF open source project
//
// Copyright (c) 2026 You are launched
// Licensed under Apache License v2.0
//
// See https://opensource.org/licenses/Apache-2.0 for license information
//
//===----------------------------------------------------------------------===//

/// An item action that can be created with an `Optional` payload, e.g. `DidLoadItem<Item?>`.
///
/// Reducers match the plain type, `DidLoadItem<Item>`, so the store replaces such an action with its plain version
/// before it reaches reducers, middlewares and loggers.
protocol _OptionalPayloadAction: Action {
    /// `false` when the action carries another action, and that one has no `Optional` payload.
    var hasOptionalPayload: Bool { get }

    /// Returns the plain version of the action, or `nil` when there is no item to deliver.
    /// `nil` elements of a collection are removed, and the action is returned even if the collection becomes empty.
    func unwrapPayload() -> (any Action)?
}

extension _OptionalPayloadAction {
    var hasOptionalPayload: Bool { true }
}

/// Lets a generic constraint recognize an `Optional`.
///
/// `Wrapped` is always `Sendable` here, because the payload of an action is. A conformance can't have
/// a marker protocol as a condition, so `Optional` only states `Equatable`.
protocol _OptionalPayload {
    associatedtype Wrapped: Equatable & Sendable

    /// The wrapped value, or `nil` when there is none.
    var optionalPayload: Wrapped? { get }
}

extension Optional: _OptionalPayload where Wrapped: Equatable {
    var optionalPayload: Wrapped? { self }
}
