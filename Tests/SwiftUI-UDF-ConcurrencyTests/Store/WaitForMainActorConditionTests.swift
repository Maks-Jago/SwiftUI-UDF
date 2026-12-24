import Foundation
import Testing
import UDFSwiftTesting

/// Tests that render windows hold the main thread for seconds. A wait must not end only because it could not look.
@Suite struct WaitForMainActorConditionTests {
    @Test @MainActor func waitOutlivesHeldMainThread() async {
        var isDone = false
        Task { @MainActor in
            holdMainThread(for: 0.6)
            await sleep(for: 0.05)
            isDone = true
        }

        #expect(await waitForMainActorCondition(timeout: 0.3) { isDone })
    }

    @Test @MainActor func waitEndsWhenConditionStaysFalse() async {
        #expect(await waitForMainActorCondition(timeout: 0.3) { false } == false)
    }
}

// MARK: - Help Methods
private extension WaitForMainActorConditionTests {
    @MainActor func holdMainThread(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }
}
