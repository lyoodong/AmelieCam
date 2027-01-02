import Foundation
import os

/// 임시: 사진을 처리하는 단계와 걸린 시간을 적어 둔다. 어디서 멈췄는지, 어디가 느린지 알기 위해서다.
enum DevelopStep: String, CaseIterable {
    case capture = "촬영"
    case raw = "RAW 현상"
    case look = "색과 HDF"
    case encode = "사진 파일 만들기"
    case save = "저장"
    case rest = "쉬는 중"

    private struct Record {
        var step = DevelopStep.capture
        var since = ProcessInfo.processInfo.systemUptime
        var seconds: [DevelopStep: Double] = [:]
        /// 바로 앞 사진의 파일 만들기와 저장. 파일을 만든 뒤에 걸린 시간은 그 사진에 적을 수 없어 다음 사진에 적는다.
        var before = ""
    }

    private static let record = OSAllocatedUnfairLock(initialState: Record())

    static var current: DevelopStep { record.withLock { $0.step } }

    /// 지금까지 단계마다 걸린 시간과 바로 앞 사진을 마무리한 시간. 예: "raw 0.16 look 0.15 before encode 0.05 save 0.09"
    static var timings: String {
        record.withLock { list($0.seconds) + ($0.before.isEmpty ? "" : " before " + $0.before) }
    }

    private static func list(_ seconds: [DevelopStep: Double]) -> String {
        allCases.compactMap { step in seconds[step].map { "\(step) " + String(format: "%.2f", $0) } }.joined(separator: " ")
    }

    static func enter(_ step: DevelopStep) {
        record.withLock { record in
            let now = ProcessInfo.processInfo.systemUptime
            if step == .raw { record.seconds = [:] } else { record.seconds[record.step, default: 0] += now - record.since }
            if step == .rest { record.before = list(record.seconds.filter { $0.key == .encode || $0.key == .save }) }
            record.step = step
            record.since = now
        }
    }
}
