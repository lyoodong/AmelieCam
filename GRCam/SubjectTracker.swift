import CoreVideo
import Foundation
import Vision

/// 눌러서 고른 물체를 촬영 화면의 영상에서 따라간다. 누른 뒤 구도를 바꿔도 초점이 그 물체에 남는다.
/// 좌표는 모두 영상 기준 0~1(좌상단 원점)이다.
final class SubjectTracker: @unchecked Sendable {
    enum Event {
        /// 물체가 여기 있다.
        case moved(CGPoint)
        /// 물체를 놓쳤다.
        case lost
        /// 물체가 사진 밖으로 나갔다.
        case left
    }

    /// 따라갈 네모의 폭. 사진 폭에 대한 비율이다.
    private static let boxWidth: CGFloat = 0.16
    /// 이보다 확신이 낮으면 놓친 것으로 본다(0~1).
    private static let confidence: Float = 0.3

    private struct Target {
        let request: VNTrackObjectRequest
        /// 누른 곳이 네모 안에서 차지하는 자리(0~1). 가장자리에서는 네모의 한가운데가 아니다.
        let anchor: CGPoint
        /// 사진에 담기는 영역.
        let area: CGRect
        let report: (Event) -> Void
    }

    private let queue = DispatchQueue(label: "camera.track", qos: .userInitiated)
    private let handler = VNSequenceRequestHandler()
    // 아래 둘은 queue에서만 쓴다.
    private var target: Target?
    /// 그만 따라갈 것. 동시에 따라갈 수 있는 수가 정해져 있어 다음 프레임에서 끝났다고 알려야 한다.
    private var finished: [VNTrackObjectRequest] = []

    private let lock = NSLock()
    private var isBusy = false

    /// `point`에 있는 물체를 따라간다. 전에 따라가던 것은 그만둔다. `report`는 프레임마다 다른 큐에서 부른다.
    func follow(_ point: CGPoint, within area: CGRect, report: @escaping (Event) -> Void) {
        queue.async { [self] in
            finish()
            let width = area.width * Self.boxWidth, height = width * Frame.aspect // 영상이 4:3이라 정사각형이 된다
            let x = min(max(point.x - width / 2, 0), 1 - width), y = min(max(point.y - height / 2, 0), 1 - height)
            // Vision은 원점이 좌하단이다.
            let box = CGRect(x: x, y: 1 - y - height, width: width, height: height)
            let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: box))
            request.trackingLevel = .fast
            target = Target(request: request, anchor: CGPoint(x: (point.x - x) / width, y: (point.y - y) / height),
                            area: area, report: report)
        }
    }

    func stop() {
        queue.async { [self] in finish() }
    }

    /// 새 프레임을 살펴본다. 앞의 프레임을 아직 보고 있으면 건너뛴다.
    func update(_ frame: CVPixelBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !isBusy else { return }
        isBusy = true
        queue.async { [self] in
            track(in: frame)
            lock.lock()
            isBusy = false
            lock.unlock()
        }
    }

    private func finish() {
        if let target { finished.append(target.request) }
        target = nil
    }

    private func track(in frame: CVPixelBuffer) {
        for request in finished {
            request.isLastFrame = true
            try? handler.perform([request], on: frame)
        }
        finished = []
        guard let target else { return }
        guard (try? handler.perform([target.request], on: frame)) != nil,
              let found = target.request.results?.first as? VNDetectedObjectObservation, found.confidence >= Self.confidence else {
            finish()
            return target.report(.lost)
        }
        target.request.inputObservation = found
        let box = found.boundingBox
        let point = CGPoint(x: box.minX + target.anchor.x * box.width, y: 1 - box.maxY + target.anchor.y * box.height)
        guard target.area.contains(point) else {
            finish()
            return target.report(.left)
        }
        target.report(.moved(point))
    }
}
