import os

/// 임시: 사진 처리가 끝나지 않을 때 어디서 멈췄는지 알려 주려고 지금 하는 일을 적어 둔다.
enum DevelopStep {
    private static let current = OSAllocatedUnfairLock(initialState: "")

    static var name: String { current.withLock { $0 } }

    static func enter(_ name: String) { current.withLock { $0 = name } }
}
