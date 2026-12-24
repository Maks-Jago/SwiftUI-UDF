//===--- Actions+_OptionalPayloadAction.swift -----------------------------===//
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

    var optionalPayload: Wrapped? { get }
}

extension Optional: _OptionalPayload where Wrapped: Equatable {
    var optionalPayload: Wrapped? { self }
}

extension Actions.DidLoadItem: _OptionalPayloadAction where M: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        item.optionalPayload.map { item in
            var action = Actions.DidLoadItem(item: item)
            action.id = id
            return action
        }
    }
}

extension Actions.DidLoadItems: _OptionalPayloadAction where M: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        Actions.DidLoadItems(items: items.compactMap(\.optionalPayload), id: id, shortDescription: shortDescription)
    }
}

extension Actions.DidUpdateItem: _OptionalPayloadAction where M: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        item.optionalPayload.map { item in
            var action = Actions.DidUpdateItem(item: item)
            action.id = id
            return action
        }
    }
}

extension Actions.DeleteItem: _OptionalPayloadAction where M: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        item.optionalPayload.map { item in
            var action = Actions.DeleteItem(item: item)
            action.id = id
            return action
        }
    }
}

extension Actions.DidLoadNestedItem: _OptionalPayloadAction where Nested: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        item.optionalPayload.map { item in
            var action = Actions.DidLoadNestedItem(parentId: parentId, item: item)
            action.id = id
            return action
        }
    }
}

extension Actions.DidLoadNestedItems: _OptionalPayloadAction where Nested: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        var action = Actions.DidLoadNestedItems(
            parentId: parentId,
            items: items.compactMap(\.optionalPayload),
            shortDescription: shortDescription
        )
        action.id = id
        return action
    }
}

extension Actions.DidLoadNestedByParents: _OptionalPayloadAction where Nested: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        var action = Actions.DidLoadNestedByParents(
            dictionary: dictionary.mapValues { $0.compactMap(\.optionalPayload) },
            shortDescription: shortDescription
        )
        action.id = id
        return action
    }
}

extension Actions.DidUpdateNestedItem: _OptionalPayloadAction where Nested: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        item.optionalPayload.map { item in
            var action = Actions.DidUpdateNestedItem(parentId: parentId, item: item)
            action.id = id
            return action
        }
    }
}

extension Actions.DeleteNestedItem: _OptionalPayloadAction where Nested: _OptionalPayload {
    func unwrapPayload() -> (any Action)? {
        item.optionalPayload.map { item in
            var action = Actions.DeleteNestedItem(parentId: parentId, item: item)
            action.id = id
            return action
        }
    }
}

extension Actions._BindableAction: _OptionalPayloadAction {
    var hasOptionalPayload: Bool {
        (value as? any _OptionalPayloadAction)?.hasOptionalPayload ?? false
    }

    func unwrapPayload() -> (any Action)? {
        guard let action = value as? any _OptionalPayloadAction else { return self }
        return action.unwrapPayload().map { Actions._BindableAction(value: $0, containerType: containerType, id: id) }
    }
}
