import CoreImage
import Foundation
import Vision

/// 촬영 화면의 영상에서 초점을 맞출 물체를 찾는다. 누르지 않았으면 장면의 주된 물체를 찾고, 누르면 그 물체를 따라간다.
/// 좌표는 모두 영상 기준 0~1(좌상단 원점)이다.
final class SubjectTracker: @unchecked Sendable {
    enum Event {
        /// 장면의 주된 물체가 여기 있다. 뚜렷한 물체가 없으면 사진 한가운데다.
        case found(CGPoint)
        /// 따라가는 물체가 여기로 움직였다.
        case moved(CGPoint)
        /// 따라가던 물체를 놓쳤다.
        case lost
        /// 따라가던 물체가 사진 밖으로 나갔다.
        case left
    }

    /// 따라갈 네모의 폭. 사진 폭에 대한 비율이다.
    private static let boxWidth: CGFloat = 0.16
    /// 이보다 확신이 낮으면 놓친 것으로 본다(0~1).
    private static let confidence: Float = 0.3
    /// 장면을 살펴보는 간격(초).
    private static let interval = 0.3
    private static let center = CGPoint(x: 0.5, y: 0.5)

    private struct Target {
        let request: VNTrackObjectRequest
        /// 누른 곳이 네모 안에서 차지하는 자리(0~1). 가장자리에서는 네모의 한가운데가 아니다.
        let anchor: CGPoint
    }

    private let queue = DispatchQueue(label: "camera.track", qos: .userInitiated)
    private let handler = VNSequenceRequestHandler()
    // 아래는 모두 queue에서만 쓴다.
    /// 사진에 담기는 영역과, 영상을 똑바로 세우려면 시계 방향으로 90도씩 돌려야 하는 횟수.
    private var area = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var turns = 0
    private var report: ((Event) -> Void)?
    private var target: Target?
    /// 그만 따라갈 것. 동시에 따라갈 수 있는 수가 정해져 있어 다음 프레임에서 끝났다고 알려야 한다.
    private var finished: [VNTrackObjectRequest] = []
    private var searchedAt = DispatchTime.now()
    /// 바로 앞에 찾은 자리. 똑바로 세운 사진 기준이다.
    private var previous: CGPoint?

    private let lock = NSLock()
    private var isBusy = false

    func look(within area: CGRect) {
        queue.async { [self] in
            self.area = area
            previous = nil
        }
    }

    func turn(_ turns: Int) {
        queue.async { [self] in
            self.turns = turns
            previous = nil
        }
    }

    /// 장면의 주된 물체를 계속 찾는다. `report`는 다른 큐에서 부른다.
    func search(report: @escaping (Event) -> Void) {
        queue.async { [self] in
            finish()
            self.report = report
        }
    }

    /// `point`에 있는 물체를 따라간다. `report`는 프레임마다 다른 큐에서 부른다.
    func follow(_ point: CGPoint, report: @escaping (Event) -> Void) {
        queue.async { [self] in
            finish()
            let width = area.width * Self.boxWidth, height = width * Frame.aspect // 영상이 4:3이라 정사각형이 된다
            let x = min(max(point.x - width / 2, 0), 1 - width), y = min(max(point.y - height / 2, 0), 1 - height)
            // Vision은 원점이 좌하단이다.
            let box = CGRect(x: x, y: 1 - y - height, width: width, height: height)
            let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: box))
            request.trackingLevel = .fast
            target = Target(request: request, anchor: CGPoint(x: (point.x - x) / width, y: (point.y - y) / height))
            self.report = report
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
            examine(frame)
            lock.lock()
            isBusy = false
            lock.unlock()
        }
    }

    private func finish() {
        if let target { finished.append(target.request) }
        target = nil
        report = nil
        previous = nil
    }

    private func examine(_ frame: CVPixelBuffer) {
        for request in finished {
            request.isLastFrame = true
            try? handler.perform([request], on: frame)
        }
        finished = []
        guard let report else { return }
        if let target {
            let event = track(target, in: frame)
            if case .moved = event {} else { finish() }
            report(event)
        } else if DispatchTime.now() >= searchedAt + Self.interval {
            searchedAt = .now()
            // 장면이 스쳐 지나갈 때 렌즈가 따라 움직이지 않게, 두 번 이어서 같은 곳일 때만 알린다.
            let place = find(in: frame), last = previous
            previous = place
            if let last, abs(place.x - last.x) < 0.1, abs(place.y - last.y) < 0.1 { report(.found(framePoint(place))) }
        }
    }

    // MARK: - 따라가기

    private func track(_ target: Target, in frame: CVPixelBuffer) -> Event {
        guard (try? handler.perform([target.request], on: frame)) != nil,
              let found = target.request.results?.first as? VNDetectedObjectObservation,
              found.confidence >= Self.confidence else { return .lost }
        target.request.inputObservation = found
        let box = found.boundingBox
        let point = CGPoint(x: box.minX + target.anchor.x * box.width, y: 1 - box.maxY + target.anchor.y * box.height)
        return area.contains(point) ? .moved(point) : .left
    }

    // MARK: - 찾기

    /// 장면에서 가장 뚜렷한 물체의 자리. 똑바로 세운 사진 기준이고, 뚜렷한 물체가 없으면 한가운데다.
    private func find(in frame: CVPixelBuffer) -> CGPoint {
        let whole = CIImage(cvPixelBuffer: frame), size = whole.extent.size
        // Core Image는 원점이 좌하단이다.
        let part = CGRect(x: area.minX * size.width, y: (1 - area.maxY) * size.height,
                          width: area.width * size.width, height: area.height * size.height).integral
        let turned = whole.cropped(to: part).oriented(Frame.orientation(turns: turns))
        let shown = turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
        let request = VNGenerateObjectnessBasedSaliencyImageRequest()
        guard (try? VNImageRequestHandler(ciImage: shown, options: [:]).perform([request])) != nil,
              let result = request.results?.first, let objects = result.salientObjects, !objects.isEmpty else { return Self.center }
        return Self.peak(of: result.pixelBuffer, keeping: previous) ?? Self.center
    }

    /// 물체일 가능성이 가장 높은 자리. 사진 한가운데에 가까울수록 유리하고, 앞에 찾은 자리가 비슷하게 높으면 그대로 둔다.
    private static func peak(of map: CVPixelBuffer, keeping previous: CGPoint?) -> CGPoint? {
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent32Float else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map), rowBytes = CVPixelBufferGetBytesPerRow(map)

        func score(_ x: Int, _ y: Int) -> Float {
            let value = (base + y * rowBytes).assumingMemoryBound(to: Float.self)[x]
            let dx = (Float(x) + 0.5) / Float(width) - 0.5, dy = (Float(y) + 0.5) / Float(height) - 0.5
            return value * (1 - 0.7 * (dx * dx + dy * dy).squareRoot())
        }

        var best: Float = 0, place = (x: 0, y: 0)
        for y in 0..<height {
            for x in 0..<width where score(x, y) > best {
                best = score(x, y)
                place = (x, y)
            }
        }
        guard best > 0 else { return nil }
        if let previous {
            let x = min(max(Int(previous.x * CGFloat(width)), 0), width - 1), y = min(max(Int(previous.y * CGFloat(height)), 0), height - 1)
            if score(x, y) >= best * 0.8 { return previous }
        }
        return CGPoint(x: (CGFloat(place.x) + 0.5) / CGFloat(width), y: (CGFloat(place.y) + 0.5) / CGFloat(height))
    }

    /// 똑바로 세운 사진의 좌표를 영상의 좌표로 되돌린다.
    private func framePoint(_ point: CGPoint) -> CGPoint {
        var result = point
        for _ in 0..<turns { result = CGPoint(x: result.y, y: 1 - result.x) }
        return CGPoint(x: area.minX + result.x * area.width, y: area.minY + result.y * area.height)
    }
}
