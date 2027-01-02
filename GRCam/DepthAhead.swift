import CoreImage
import CoreVideo

/// 추정한 거리.
struct Depth {
    let width: Int
    let height: Int
    /// 가까울수록 크다.
    let values: [Float]

    func value(at point: CGPoint) -> Float {
        let x = min(max(Int(point.x * CGFloat(width)), 0), width - 1), y = min(max(Int(point.y * CGFloat(height)), 0), height - 1)
        return values[y * width + x]
    }

    /// 두 결과가 다른 정도. 0이면 같다. 숫자가 아닌 값이 섞였으면 무한대다.
    func difference(from other: Depth) -> Float {
        guard values.count == other.values.count else { return .infinity }
        var apart: Float = 0, total: Float = 0
        for (value, expected) in zip(values, other.values) {
            apart += abs(value - expected)
            total += abs(expected)
        }
        let result = apart / total
        return result.isFinite ? result : .infinity
    }

    /// 촬영 화면에서 구한 거리를 사진의 자리로 옮긴다.
    func moved(by match: fm_match) -> Depth {
        let moved = [Float](unsafeUninitializedCapacity: values.count) { output, count in
            let to = output.baseAddress
            values.withUnsafeBufferPointer { input in
                withUnsafePointer(to: match) { match in
                    GREngine.parallel(rows: height, band: 32) { fm_move(input.baseAddress, Int32(width), Int32(height), match, to, $0, $1) }
                }
            }
            count = values.count
        }
        return Depth(width: width, height: height, values: moved)
    }
}

/// 화각과 든 방향. 이것이 다르면 촬영 화면에서 구한 거리를 사진에 쓸 수 없다.
struct Framing: Equatable {
    var focal: FocalLength
    var isSelfie = false
    /// 센서의 그림을 바로 세우려면 시계 방향으로 90도씩 돌리는 횟수.
    var turns = 0

    /// 촬영 화면을 저장하는 사진과 같은 모습으로 만들려면 시계 방향으로 90도씩 돌리는 횟수.
    /// 셀카 영상은 센서를 반 바퀴 돌려 좌우를 뒤집은 것이고 사진도 뒤집어 저장하므로, 뒤집지 않고 돌리기만 하면 된다.
    var viewTurns: Int { isSelfie ? (6 - turns) % 4 : turns }
}

/// 두 그림이 얼마나 움직였는지 견주는 데 쓰는 작은 회색 그림.
struct Sketch {
    let width: Int
    let height: Int
    private let values: [Float]

    /// `pixels`를 시계 방향으로 90도씩 `turns`번 돌려서 줄인다.
    init(of pixels: Pixels, turns: Int = 0) {
        let isTall = pixels.height > pixels.width
        var w = Int(isTall ? FM_SHORT : FM_LONG), h = Int(isTall ? FM_LONG : FM_SHORT)
        var small = [UInt8](repeating: 0, count: w * h * 4)
        pixels.data.withUnsafeBytes { raw in
            small.withUnsafeMutableBufferPointer { output in
                let from = raw.bindMemory(to: UInt8.self).baseAddress, to = output.baseAddress, width = w, height = h
                GREngine.parallel(rows: height, band: 15) {
                    lb_shrink(from, Int32(pixels.width), Int32(pixels.height), to, Int32(width * 4), Int32(width), Int32(height), $0, $1)
                }
            }
        }
        // 줄인 그림은 파랑, 초록, 빨강 순서다.
        var gray = [Float](repeating: 0, count: w * h)
        for i in 0..<w * h {
            let blue = Float(small[i * 4]), green = Float(small[i * 4 + 1]), red = Float(small[i * 4 + 2])
            gray[i] = (blue * 0.11 + green * 0.59 + red * 0.3) / 255
        }
        for _ in 0..<turns {
            let before = gray
            for y in 0..<w { for x in 0..<h { gray[y * h + x] = before[(h - 1 - x) * w + y] } }
            swap(&w, &h)
        }
        width = w
        height = h
        values = gray
    }

    /// 이 그림의 자리가 `other`의 어디인지 찾는다.
    func match(_ other: Sketch) -> fm_match? {
        guard width == other.width, height == other.height else { return nil }
        var found = fm_match()
        return fm_find(values, other.values, Int32(width), Int32(height), &found) != 0 ? found : nil
    }
}

/// 셔터를 누르기 전에 촬영 화면에서 거리를 미리 구해 둔다.
/// 거리 추정은 사진을 처리할 때 가장 오래 걸리는 일이라(아이폰 15 프로에서 0.57초), 찍은 뒤에 시작하면 그만큼 저장이 늦어진다.
/// 장면이 그대로면 한 번 구한 것을 계속 쓰고, 구도나 피사체가 움직이면 멈춘 뒤에 다시 구한다.
/// 찍는 순간에 쓸 만한 것이 없으면 그때의 화면에서 바로 구하기 시작한다. 사진이 넘어오기를 기다리는 시간만큼은 번다.
/// 찍힌 사진이 그때의 화면과 다르면 쓰지 않는다. 그러면 사진에서 직접 구한다.
final class DepthAhead: @unchecked Sendable {
    /// 촬영 화면끼리는 밝기와 색이 같으므로 꼼꼼히 견준다. 맥에서 흉내 내 보니 손떨림만 있으면 가장 다른 칸도 0.86 이상 같았고,
    /// 결과가 달라질 만큼 피사체가 움직이면 0.78 아래로 떨어졌다.
    private static let alike: Float = 0.85, worst: Float = 0.8
    /// 구한 뒤로 이보다 많이 움직였으면(사진의 폭에 대한 비율) 다시 구한다. 화면 밖이던 곳의 거리는 모른다.
    private static let near: Float = 0.04
    /// 찍는 순간의 화면과 사진은 이만큼까지 움직여도 쓴다.
    private static let farthest: Float = 0.08
    /// 바로 앞의 화면과 견주어 이만큼 움직이지 않으면 구도를 잡은 것으로 본다.
    private static let steady: Float = 0.03
    /// 사진은 RAW에서 만들어 촬영 화면과 밝기와 색이 다르다. 자리를 제대로 찾았는지만 본다.
    private static let photoAlike: Float = 0.6
    /// 촬영 화면을 살펴보는 간격(초). 구해 둔 것을 쓸 수 있는 동안에는 덜 자주 본다.
    private static let interval = 0.1, restingInterval = 0.2

    /// 거리 하나를 구하는 일.
    fileprivate final class Estimate {
        let sketch: Sketch
        let framing: Framing
        let done = DispatchGroup()
        var depth: Depth?
        /// 마지막으로 본 촬영 화면에도 맞으면 true.
        var isFresh = true

        init(sketch: Sketch, framing: Framing) {
            self.sketch = sketch
            self.framing = framing
        }
    }

    /// 사진 한 장에 쓸 거리. 찍는 순간의 화면을 보고 정한다. 그 뒤에 아이폰을 움직여도 바뀌지 않는다.
    final class Shot: @unchecked Sendable {
        fileprivate let chosen = DispatchGroup()
        fileprivate var estimate: Estimate?
        /// 찍은 뒤에 구하기 시작했으면 true.
        fileprivate var isLate = false
    }

    /// 임시: 미리 구한 거리를 사진에 쓴 결과. EXIF에 남긴다.
    struct Report {
        /// 1이면 찍기 전에 구한 것, 2면 찍는 순간의 화면에서 구한 것을 썼고, 0이면 사진에서 구했다.
        var source = 0
        /// 사진과 그 화면이 같은 정도와, 가장 다른 칸이 같은 정도, 움직인 거리.
        var alike: Float = 0, worst: Float = 0, shift: Float = 0
    }

    private let queue: DispatchQueue
    private let estimate: (CVPixelBuffer) -> Depth?
    private let makeInput: () -> CVPixelBuffer?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    // 아래는 잠근 채로 읽고 쓴다.
    private var finished: Estimate?
    private var running: Estimate?
    private var latest: (sketch: Sketch, framing: Framing, time: Double)?
    /// 셔터를 눌러 다음 촬영 화면을 기다리는 사진.
    private var waiting: [Shot] = []
    /// 찍고 나서 아직 처리를 마치지 않은 사진 수. 그동안에는 뉴럴 엔진을 사진에 양보한다.
    private var shooting = 0

    /// `makeInput`은 거리를 미리 구할 수 없으면 nil을 돌려준다. `estimate`는 `queue`에서만 부른다.
    init(queue: DispatchQueue, makeInput: @escaping () -> CVPixelBuffer?, estimate: @escaping (CVPixelBuffer) -> Depth?) {
        self.queue = queue
        self.makeInput = makeInput
        self.estimate = estimate
    }

    /// 촬영 화면이 새로 나올 때마다 비디오 큐에서 부른다. `frame`은 사진에 담기는 만큼 자른 영상, `shown`은 그것을 줄여 색을 입히기 전의 픽셀이다.
    func watch(_ frame: CIImage, shown: Pixels, framing: Framing) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let wait = !waiting.isEmpty ? 0 : finished?.isFresh == true ? Self.restingInterval : Self.interval
        let isDue = now - (latest?.time ?? 0) >= wait, previous = latest, known = [finished, running].compactMap { $0 }
        lock.unlock()
        guard isDue else { return }

        let sketch = Sketch(of: shown, turns: framing.viewTurns)
        let fresh = known.map { $0.framing == framing && Self.isSame(sketch, $0.sketch) }
        // 구도를 잡는 중이면 거리를 구해도 곧 쓸 수 없게 된다. 쓸 것이 있으면 견주지 않는다.
        let isSteady = !fresh.contains(true) && (previous.map { $0.framing == framing && Self.isSame(sketch, $0.sketch, within: Self.steady) } ?? false)
        let isHot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue

        lock.lock()
        defer { lock.unlock() }
        for (estimate, isFresh) in zip(known, fresh) { estimate.isFresh = isFresh }
        latest = (sketch, framing, now)
        var best = [finished, running].compactMap { $0 }.first { $0.isFresh }, isLate = false
        if best == nil, !waiting.isEmpty || shooting == 0 && running == nil && isSteady && !isHot,
           let input = draw(frame, turns: framing.viewTurns) {
            best = start(Estimate(sketch: sketch, framing: framing), input)
            isLate = true
        }
        for shot in waiting {
            shot.estimate = best
            shot.isLate = isLate
            shot.chosen.leave()
        }
        waiting = []
    }

    /// 잠근 채로 부른다.
    private func start(_ next: Estimate, _ input: CVPixelBuffer) -> Estimate {
        running = next
        next.done.enter()
        queue.async { [self] in
            let depth = estimate(input)
            lock.lock()
            next.depth = depth
            if depth != nil { finished = next }
            if running === next { running = nil }
            lock.unlock()
            next.done.leave()
        }
        return next
    }

    /// 카메라에 사진을 맡기기 바로 전에 부른다. 사진의 처리를 마치면 `finish`를 부른다.
    func shoot() -> Shot {
        let shot = Shot()
        shot.chosen.enter()
        lock.lock()
        defer { lock.unlock() }
        waiting.append(shot)
        shooting += 1
        return shot
    }

    /// 사진의 처리를 마쳤다.
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        shooting -= 1
    }

    /// 찍힌 사진에 맞는 거리. 구하는 중이면 기다린다. 쓸 것이 없으면 nil.
    func take(_ shot: Shot, for photo: Pixels, framing: Framing) -> (depth: Depth, report: Report)? {
        // 사진보다 촬영 화면이 먼저 나온다. 카메라가 멈추면 나오지 않으므로 잠깐만 기다린다.
        guard shot.chosen.wait(timeout: .now() + 0.05) == .success, let estimate = shot.estimate, estimate.framing == framing,
              let match = Sketch(of: photo).match(estimate.sketch), match.alike >= Self.photoAlike, match.shift <= Self.farthest else { return nil }
        estimate.done.wait()
        let report = Report(source: shot.isLate ? 2 : 1, alike: match.alike, worst: match.worst, shift: match.shift)
        return estimate.depth.map { ($0.moved(by: match), report) }
    }

    private static func isSame(_ sketch: Sketch, _ other: Sketch, within distance: Float = near) -> Bool {
        guard let match = sketch.match(other) else { return false }
        return match.alike >= alike && match.worst >= worst && match.shift <= distance
    }

    /// 거리 모델에 넣을 그림. 사진과 같은 방향으로 세운다.
    private func draw(_ frame: CIImage, turns: Int) -> CVPixelBuffer? {
        guard let input = makeInput() else { return nil }
        let turned = frame.oriented(Frame.orientation(turns: turns)), extent = turned.extent
        let size = CGSize(width: CVPixelBufferGetWidth(input), height: CVPixelBufferGetHeight(input))
        let shown = turned.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)).clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height))
        context.render(shown, to: input, bounds: CGRect(origin: .zero, size: size), colorSpace: Pixels.colorSpace)
        return input
    }
}
