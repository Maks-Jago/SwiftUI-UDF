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

extension _OptionalPayloadAction {
    var hasOptionalPayload: Bool { true }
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
