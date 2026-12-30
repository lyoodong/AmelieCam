import Foundation
import os

/// 임시: 사진을 처리하는 단계와 걸린 시간을 적어 둔다. 어디서 멈췄는지, 어디가 느린지 알기 위해서다.
enum DevelopStep: String, CaseIterable {
    case capture = "촬영"
    case raw = "RAW 현상"
    case depth = "거리 추정"
    case subject = "얼굴과 물체 찾기"
    case blur = "배경 흐림"
    case look = "색과 HDF"
    case encode = "사진 파일 만들기"
    case save = "저장"

    private struct Record {
        var step = DevelopStep.capture
        var since = ProcessInfo.processInfo.systemUptime
        var seconds: [DevelopStep: Double] = [:]
    }

    private static let record = OSAllocatedUnfairLock(initialState: Record())

    static var current: DevelopStep { record.withLock { $0.step } }

    /// 지금까지 단계마다 걸린 시간. 예: "raw 0.41 depth 0.80"
    static var timings: String {
        record.withLock { record in
            allCases.compactMap { step in record.seconds[step].map { "\(step) " + String(format: "%.2f", $0) } }.joined(separator: " ")
        }
    }

    static func enter(_ step: DevelopStep) {
        record.withLock { record in
            let now = ProcessInfo.processInfo.systemUptime
            if step == .raw { record.seconds = [:] } else { record.seconds[record.step, default: 0] += now - record.since }
            record.step = step
            record.since = now
        }
    }
}
