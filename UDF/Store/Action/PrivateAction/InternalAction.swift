import Foundation
import SwiftUI

struct InternalAction: Action {
    let value: any Action
    let fileName: String
    let functionName: String
    let lineNumber: Int

    var animation: Animation?
    var silent: Bool
    var delay: Delay?

    private let actionDescription: String

    init(
        _ value: any Action,
        animation: Animation? = nil,
        silent: Bool = false,
        delay: Delay? = nil,
        fileName: String = #file,
        functionName: String = #function,
        lineNumber: Int = #line
    ) {
        self.value = value
        self.animation = animation
        self.fileName = fileName
        self.functionName = functionName
        self.lineNumber = lineNumber
        self.silent = silent
        self.delay = delay

        let fileURL = NSURL(fileURLWithPath: fileName).lastPathComponent ?? "Unknown file"
        if let animation {
            actionDescription =
                "\(String(describing: value)), animation: \(String(describing: animation)) from \(fileURL) - \(functionName) at line \(lineNumber)"
        } else {
            actionDescription = "\(String(describing: value)) from \(fileURL) - \(functionName) at line \(lineNumber)"
        }
    }
}

// MARK: - Equatable
extension InternalAction: Equatable {
    public static func == (lhs: InternalAction, rhs: InternalAction) -> Bool {
        areEqual(lhs.value, rhs.value)
    }
}

// MARK: - CustomDebugStringConvertible
extension InternalAction: CustomDebugStringConvertible {
    public var debugDescription: String {
        actionDescription
    }
}

// MARK: - ActionGroup
extension InternalAction {
    /// Flattens action groups into the list of actions to process, without duplicates.
    ///
    /// - Parameters:
    ///   - unwrapBindable: Whether the inner action of a bindable action is added to the list too.
    ///   - isIncluded: Tells which actions to keep.
    /// - Returns: The flattened actions.
    func unwrapActions(unwrapBindable: Bool = true, isIncluded: ((_ action: InternalAction) -> Bool) = { _ in true }) -> [InternalAction] {
        var result: [InternalAction] = []
        var stack = [self]

        while !stack.isEmpty {
            let current = stack.removeLast()

            switch current.value {
            case let bindableAction as any _AnyBindableAction:
                // Add the bindable action
                if isIncluded(current), !result.contains(where: { areEqual($0.value, current.value) }) {
                    result.append(current)
                }

                guard unwrapBindable else { continue }

                // Create and add the unwrapped action
                let unwrapped = InternalAction(
                    bindableAction.value,
                    animation: current.animation,
                    silent: current.silent,
                    delay: current.delay,
                    fileName: current.fileName,
                    functionName: current.functionName,
                    lineNumber: current.lineNumber
                )

                stack.append(unwrapped)

            case let actionGroup as ActionGroup:
                // Add all actions from the group to the stack
                stack.append(contentsOf: actionGroup._actions)

            default:
                if isIncluded(current), !result.contains(where: { areEqual($0.value, current.value) }) {
                    result.append(current)
                }
            }
        }

        return result
    }

    func findDelayedActions() -> [InternalAction] {
        // A bindable action is unwrapped when it is reduced, returning its inner action here would reduce it twice
        self.unwrapActions(unwrapBindable: false, isIncluded: { $0.delay != nil })
    }
}
