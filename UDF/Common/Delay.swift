
import Foundation

struct Delay {
    private var value: TimeInterval
    private var fireDate: Date

    init(_ value: TimeInterval) {
        self.value = value
        self.fireDate = Date()
    }

    /// The delay the action was created with.
    var interval: TimeInterval {
        value
    }

    var delayTime: TimeInterval {
        let diff = Date().timeIntervalSince(fireDate)
        return max(0, value - diff)
    }
}
