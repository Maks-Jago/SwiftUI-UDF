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
    func unwrapActions(
        unwrapBindable: Bool = true,
        isIncluded: ((_ action: InternalAction) -> Bool) = { _ in true }
    ) -> [InternalAction] {
        var result: [InternalAction] = []
        var stack = [self]

        // Excluded actions must not take part in the deduplication,
        // otherwise a delayed action hides an equal immediate one.
        func appendIfNeeded(_ action: InternalAction) {
            guard isIncluded(action), !result.contains(where: { areEqual($0.value, action.value) }) else { return }
            result.append(action)
        }

        while !stack.isEmpty {
            let current = stack.removeLast()

            switch current.value {
            case let bindableAction as any _AnyBindableAction:
                // Add the bindable action
                appendIfNeeded(current)

                guard unwrapBindable else { continue }

                // Create the unwrapped action and add it to the stack, it can be bindable as well
                stack.append(InternalAction(
                    bindableAction.value,
                    animation: current.animation,
                    silent: current.silent,
                    delay: current.delay,
                    fileName: current.fileName,
                    functionName: current.functionName,
                    lineNumber: current.lineNumber
                ))

            case let actionGroup as ActionGroup:
                // Add all actions from the group to the stack, a binded group keeps the delay on its wrapper
                stack.append(contentsOf: actionGroup._actions.map { action in
                    var mutableCopy = action
                    mutableCopy.delay = action.delay ?? current.delay
                    return mutableCopy
                })

            default:
                appendIfNeeded(current)
            }
        }

        return result
    }

    func findDelayedActions() -> [InternalAction] {
        // Each delayed action is dispatched on its own and unwrapped again when it is reduced,
        // so a bindable action must stay wrapped here, otherwise its value is reduced twice.
        self.unwrapActions(unwrapBindable: false, isIncluded: { $0.delay != nil })
    }
}
