import CoreML
import CoreVideo
import Vision

/// 사진 한 장에서 거리를 추정해 초점 밖을 렌즈처럼 흐린다. `apply`는 한 큐에서만 부른다.
/// 거리는 Depth Anything V2 Small(Apache 2.0)이 추정하고, 흐림은 lens_blur.c가 계산한다.
final class LensBlur: @unchecked Sendable {
    private static let modelName = "DepthAnythingV2Small1036"
    /// 모델의 고정된 입력 크기. 바꾸려면 Tools/make_depth_model.py로 다시 변환한다.
    /// 세로 사진도 늘려서 넣는다. 여백을 두거나 눕히는 것보다 정확했다.
    private static let inputWidth = 1036, inputHeight = 784

    /// 모델 준비를 시작하고 이 시간(초)이 지나면 더 기다리지 않는다. 준비될 때까지 찍은 사진은 흐리지 않고 저장한다.
    private static let patience = 10.0
    /// GPU용 준비가 이 시간(초) 안에 끝나지 않으면 멈춘 것으로 보고 CPU용으로 새로 준비한다.
    private static let gpuPatience = 5.0

    /// 준비된 모델. 처음 끝난 하나만 쓴다.
    private struct Prepared {
        let model: MLModel
        let isCPU: Bool
        let seconds: Double
    }

    private let preparing = DispatchGroup()
    private let start = DispatchTime.now()
    private let lock = NSLock()
    /// 한 번만 쓰고, 준비가 끝난 뒤에만 읽는다.
    private var prepared: Prepared?

    /// 첫 사진이 늦지 않게 모델을 바로 준비한다. 오래 걸리거나 끝나지 않아도 사진 저장을 막지 않게 따로 돌린다.
    init() {
        preparing.enter()
        let queue = DispatchQueue.global(qos: .userInitiated), gpu = DispatchGroup()
        queue.async(group: gpu) { [self] in
            if !prepare(.cpuAndGPU) { _ = prepare(.cpuAndGPU) } // 오류로 끝나면 한 번 더 불러온다
        }
        // 멈춘 준비는 취소할 수 없어 그대로 두고 새로 시작한다. CPU는 느리지만 기기에 맞게 바꾸는 일이 거의 없다.
        queue.async { [self] in
            _ = gpu.wait(timeout: start + Self.gpuPatience)
            if status == nil { _ = prepare(.cpuOnly) }
        }
    }

    /// 모델을 준비하는 데 걸린 시간(초)과 CPU를 쓰는지. 아직 끝나지 않았으면 nil.
    var status: (seconds: Double, isCPU: Bool)? {
        guard preparing.wait(timeout: .now()) == .success, let prepared else { return nil }
        return (prepared.seconds, prepared.isCPU)
    }

    /// 모델이 준비되거나 기다릴 시간이 지나면 메인 큐에서 한 번 부른다. 준비됐으면 true.
    func whenPrepared(_ action: @escaping @MainActor @Sendable (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let isPrepared = waitForModel()
            DispatchQueue.main.async { action(isPrepared) }
        }
    }

    private func waitForModel() -> Bool { preparing.wait(timeout: start + Self.patience) == .success }

    /// 모델을 불러와 빈 그림으로 한 번 계산해 본다. 처음 계산할 때 마저 하는 준비도 여기서 끝난다.
    private func prepare(_ units: MLComputeUnits) -> Bool {
        let configuration = MLModelConfiguration()
        // 뉴럴 엔진은 쓰지 않는다. 앱을 새로 깐 뒤 모델을 기기에 맞게 바꾸다가 멈출 수 있다.
        configuration.computeUnits = units
        guard let url = Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc"),
              let model = try? MLModel(contentsOf: url, configuration: configuration),
              let blank = Self.makeInput(), Self.predict(blank, with: model) != nil else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard prepared == nil else { return true }
        let nanoseconds = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
        prepared = Prepared(model: model, isCPU: units == .cpuOnly, seconds: Double(nanoseconds) / 1e9)
        preparing.leave()
        return true
    }

    /// 선명해야 하는 곳과 그곳까지의 거리.
    struct Focus {
        /// 똑바로 세운 사진 속 0~1 좌표(좌상단 원점). 얼굴이 여럿이면 모두 넣는다.
        var points: [CGPoint]
        /// 그 가운데 가장 가까운 곳까지의 거리(m)의 역수.
        var diopters: Float
    }

    /// 똑바로 세운 사진의 초점 밖을 흐린다. `strength`는 흐림의 세기(1이면 35mm f/1.0).
    /// 셀카면 `selfie`에 화각과 눌러서 초점을 맞췄는지를 넣는다. 얼굴을 찾아 초점과 거리를 다시 정한다.
    /// 거리를 추정하지 못하면 nil. 실제로 쓴 초점도 함께 돌려준다.
    func apply(to source: LinearPixels, gain: Float, focus asked: Focus, strength: Float,
               selfie: (focal: FocalLength, isTapped: Bool)?) -> (pixels: LinearPixels, focus: Focus)? {
        DevelopStep.enter(.depth)
        // 거리와 물체는 사람이 보는 것과 같은 밝기의 그림에서 찾는다.
        let shown = GREngine.proxy(of: source, gain: gain)
        guard let depth = estimateDepth(of: shown) else { return nil }
        DevelopStep.enter(.subject)
        let vision = shown.makeImage().map { VNImageRequestHandler(cgImage: $0, options: [:]) }
        var focus = asked
        if let selfie, let vision {
            focus = focusOnFaces(asked, isTapped: selfie.isTapped, focal: selfie.focal,
                                 isPortrait: source.height > source.width, depth: depth, vision: vision)
        }
        let points = focus.points.map { lb_point(x: Float($0.x), y: Float($0.y)) }
        let subject = vision.flatMap { findSubject(at: points, vision: $0) }
        DevelopStep.enter(.blur)
        var result = LinearPixels(width: source.width, height: source.height)
        // C가 흐림을 다 계산할 때까지 물체 그림을 읽으므로, 그동안 메모리를 붙잡아 둔다.
        let succeeded = (subject?.values ?? []).withUnsafeBufferPointer { mask in
            source.data.withUnsafeBytes { input in
                result.data.withUnsafeMutableBytes { output -> Bool in
                    guard let job = lb_create(input.bindMemory(to: UInt16.self).baseAddress, Int32(source.width), Int32(source.height),
                                              depth.values, Int32(depth.width), Int32(depth.height),
                                              points, Int32(points.count), focus.diopters, strength,
                                              subject == nil ? nil : mask.baseAddress,
                                              Int32(subject?.width ?? 0), Int32(subject?.height ?? 0),
                                              output.bindMemory(to: UInt16.self).baseAddress) else { return false }
                    defer { lb_destroy(job) }
                    for pass in 0..<lb_pass_count() {
                        GREngine.parallel(rows: Int(lb_pass_rows(job, pass)), band: 16) { lb_run(job, pass, $0, $1) }
                    }
                    return true
                }
            }
        }
        return succeeded ? (result, focus) : nil
    }

    // MARK: - 거리

    private struct Depth {
        let width: Int
        let height: Int
        /// 가까울수록 크다.
        let values: [Float]

        func value(at point: CGPoint) -> Float {
            let x = min(max(Int(point.x * CGFloat(width)), 0), width - 1), y = min(max(Int(point.y * CGFloat(height)), 0), height - 1)
            return values[y * width + x]
        }
    }

    private func estimateDepth(of source: Pixels) -> Depth? {
        guard waitForModel(), let model = prepared?.model,
              let input = modelInput(from: source), let map = Self.predict(input, with: model),
              CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent16Half else { return nil }

        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        var values: [Float] = []
        values.reserveCapacity(width * height)
        for y in 0..<height {
            let row = (base + y * rowBytes).assumingMemoryBound(to: Float16.self)
            for x in 0..<width { values.append(Float(row[x])) }
        }
        return Depth(width: width, height: height, values: values)
    }

    private static func predict(_ input: CVPixelBuffer, with model: MLModel) -> CVPixelBuffer? {
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)]),
              let output = try? model.prediction(from: features) else { return nil }
        return output.featureValue(for: "depth")?.imageBufferValue
    }

    private static func makeInput() -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, inputWidth, inputHeight, kCVPixelFormatType_32BGRA, options, &created)
        return created
    }

    private func modelInput(from source: Pixels) -> CVPixelBuffer? {
        guard let buffer = Self.makeInput() else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        source.data.withUnsafeBytes { raw in
            lb_shrink(raw.bindMemory(to: UInt8.self).baseAddress, Int32(source.width), Int32(source.height),
                      base.assumingMemoryBound(to: UInt8.self), Int32(CVPixelBufferGetBytesPerRow(buffer)),
                      Int32(Self.inputWidth), Int32(Self.inputHeight))
        }
        return buffer
    }

    // MARK: - 얼굴

    /// 어른 얼굴의 폭(m). 사람마다 1할쯤 다르다.
    private static let faceWidth: CGFloat = 0.15

    /// 셀카에서는 얼굴에 초점을 맞춘다. 앞면 카메라의 렌즈 위치로는 거리를 알 수 없어, 얼굴이 크게 찍힐수록 가깝다고 보고 잰다.
    /// 다른 곳을 눌렀으면 그곳을 그대로 두고 거리만 얼굴과 견줘 정한다. 얼굴이 없으면 받은 초점을 그대로 쓴다.
    private func focusOnFaces(_ asked: Focus, isTapped: Bool, focal: FocalLength, isPortrait: Bool, depth: Depth,
                              vision: VNImageRequestHandler) -> Focus {
        let request = VNDetectFaceRectanglesRequest()
        guard (try? vision.perform([request])) != nil, let faces = request.results,
              let nearest = faces.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return asked }
        // Vision은 원점이 좌하단이다.
        func center(_ face: VNFaceObservation) -> CGPoint { CGPoint(x: face.boundingBox.midX, y: 1 - face.boundingBox.midY) }
        // 필름의 긴 변은 36mm다. 세워 찍은 사진에서는 얼굴의 폭이 짧은 변에 대한 비율이라 긴 변으로 바꾼다.
        let size = isPortrait ? nearest.boundingBox.width / Frame.aspect : nearest.boundingBox.width
        let diopters = Float(size * 36 / (CGFloat(focal.rawValue) * Self.faceWidth))
        if isTapped, let point = asked.points.first {
            return Focus(points: [point], diopters: diopters * depth.value(at: point) / max(depth.value(at: center(nearest)), 1e-3))
        }
        // 함께 찍는 사람도 선명하게 둔다. 뒤에 지나가는 작은 얼굴은 뺀다.
        let together = faces.filter { $0.boundingBox.width * 2 >= nearest.boundingBox.width }
        return Focus(points: together.map(center), diopters: diopters)
    }

    // MARK: - 물체

    private struct Subject {
        let width: Int
        let height: Int
        /// 물체는 255, 배경은 0, 머리카락 같은 경계는 그 사이.
        let values: [UInt8]
    }

    /// 초점이 놓인 물체를 사진에서 따낸다. 비스듬한 물체도 통째로 선명하게 두기 위해서다. 없으면 nil.
    private func findSubject(at points: [lb_point], vision: VNImageRequestHandler) -> Subject? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        guard (try? vision.perform([request])) != nil, let found = request.results?.first else { return nil }
        let instances = IndexSet(points.compactMap { Self.instance(at: $0, in: found.instanceMask) })
        guard !instances.isEmpty, let mask = try? found.generateScaledMaskForImage(forInstances: instances, from: vision),
              CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float else { return nil }

        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let width = CVPixelBufferGetWidth(mask), height = CVPixelBufferGetHeight(mask)
        let rowBytes = CVPixelBufferGetBytesPerRow(mask)
        let values = [UInt8](unsafeUninitializedCapacity: width * height) { output, count in
            for y in 0..<height {
                let row = (base + y * rowBytes).assumingMemoryBound(to: Float.self)
                for x in 0..<width { output[y * width + x] = UInt8(max(0, min(1, row[x])) * 255 + 0.5) }
            }
            count = width * height
        }
        return Subject(width: width, height: height, values: values)
    }

    /// 초점 둘레에서 가장 넓은 물체의 번호. 초점이 가장자리에 걸칠 수 있어 둘레의 1/4만 차지해도 고른다. 없으면 nil.
    private static func instance(at point: lb_point, in labels: CVPixelBuffer) -> Int? {
        guard CVPixelBufferGetPixelFormatType(labels) == kCVPixelFormatType_OneComponent8 else { return nil }
        CVPixelBufferLockBaseAddress(labels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(labels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(labels) else { return nil }
        let width = CVPixelBufferGetWidth(labels), height = CVPixelBufferGetHeight(labels)
        let rowBytes = CVPixelBufferGetBytesPerRow(labels), radius = max(1, max(width, height) / 50)
        let centerX = Int(max(0, min(1, point.x)) * Float(width - 1)), centerY = Int(max(0, min(1, point.y)) * Float(height - 1))
        var counts = [Int](repeating: 0, count: 256), total = 0
        for y in max(0, centerY - radius)...min(height - 1, centerY + radius) {
            let row = (base + y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in max(0, centerX - radius)...min(width - 1, centerX + radius) {
                counts[Int(row[x])] += 1
                total += 1
            }
        }
        // 0은 배경이다
        guard let widest = (1..<256).max(by: { counts[$0] < counts[$1] }), counts[widest] * 4 >= total else { return nil }
        return widest
    }
}
