import CoreML
import CoreVideo
import Vision

/// 사진 한 장에서 거리를 추정해 초점 밖을 렌즈처럼 흐린다. 한 큐에서만 쓴다.
/// 거리는 Depth Anything V2 Small(Apache 2.0)이 추정하고, 흐림은 lens_blur.c가 계산한다.
final class LensBlur {
    private static let modelName = "DepthAnythingV2Small1036"
    /// 모델의 고정된 입력 크기. 바꾸려면 Tools/make_depth_model.py로 다시 변환한다.
    /// 세로 사진도 늘려서 넣는다. 여백을 두거나 눕히는 것보다 정확했다.
    private static let inputWidth = 1036, inputHeight = 784

    private lazy var model: MLModel? = {
        guard let url = Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc") else { return nil }
        return try? MLModel(contentsOf: url)
    }()

    /// 모델을 미리 불러온다.
    func prepare() { _ = model }

    /// `focus`는 눌러서 초점을 맞춘 곳(0~1, 좌상단 원점), `diopters`는 렌즈가 초점을 맞춘 거리(m)의 역수.
    /// 장면이 누워 있으면 거리를 틀리게 추정하므로 `turns`만큼 세워서 처리하고 다시 눕힌다. 거리를 추정하지 못하면 nil.
    func apply(to source: Pixels, focus: CGPoint?, diopters: Float, turns: Int, colorSpace: CGColorSpace) -> Pixels? {
        var point = focus
        for _ in 0..<turns { point = point.map { CGPoint(x: 1 - $0.y, y: $0.x) } }
        return blur(source.turned(turns), focus: point, diopters: diopters, colorSpace: colorSpace)?.turned((4 - turns) % 4)
    }

    private func blur(_ source: Pixels, focus: CGPoint?, diopters: Float, colorSpace: CGColorSpace) -> Pixels? {
        guard let depth = estimateDepth(of: source) else { return nil }
        let vision = source.makeImage(colorSpace: colorSpace).map { VNImageRequestHandler(cgImage: $0, options: [:]) }
        let faces = focus == nil ? vision.map(findFaces) ?? [] : []
        let points = focusPoints(tapped: focus, faces: faces)
        let distance = Self.diopters(of: faces, in: source) ?? diopters
        let subject = vision.flatMap { findSubject(at: points, vision: $0) }
        var result = Pixels(width: source.width, height: source.height)
        // C가 흐림을 다 계산할 때까지 물체 그림을 읽으므로, 그동안 메모리를 붙잡아 둔다.
        let succeeded = (subject?.values ?? []).withUnsafeBufferPointer { mask in
            source.data.withUnsafeBytes { input in
                result.data.withUnsafeMutableBytes { output -> Bool in
                    guard let job = lb_create(input.bindMemory(to: UInt8.self).baseAddress, Int32(source.width), Int32(source.height),
                                              depth.values, Int32(depth.width), Int32(depth.height),
                                              points, Int32(points.count), distance,
                                              subject == nil ? nil : mask.baseAddress,
                                              Int32(subject?.width ?? 0), Int32(subject?.height ?? 0),
                                              output.bindMemory(to: UInt8.self).baseAddress) else { return false }
                    defer { lb_destroy(job) }
                    let band = 16
                    for pass in 0..<lb_pass_count() {
                        let rows = Int(lb_pass_rows(job, pass))
                        DispatchQueue.concurrentPerform(iterations: (rows + band - 1) / band) { index in
                            lb_run(job, pass, Int32(index * band), Int32(min(rows, (index + 1) * band)))
                        }
                    }
                    return true
                }
            }
        }
        return succeeded ? result : nil
    }

    // MARK: - 거리

    private struct Depth {
        let width: Int
        let height: Int
        /// 가까울수록 크다.
        let values: [Float]
    }

    private func estimateDepth(of source: Pixels) -> Depth? {
        guard let model, let input = modelInput(from: source),
              let features = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)]),
              let output = try? model.prediction(from: features),
              let map = output.featureValue(for: "depth")?.imageBufferValue,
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

    private func modelInput(from source: Pixels) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, Self.inputWidth, Self.inputHeight, kCVPixelFormatType_32BGRA, options, &created)
        guard let buffer = created else { return nil }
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

    // MARK: - 초점

    /// 얼굴들의 자리(0~1, 좌하단 원점). 멀리 지나가는 사람은 뺀다.
    private func findFaces(vision: VNImageRequestHandler) -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        try? vision.perform([request])
        let faces = (request.results ?? []).map(\.boundingBox)
        let largest = faces.map(\.height).max() ?? 0
        return faces.filter { $0.height > 0.04 && $0.height > largest * 0.4 }
    }

    /// 누른 곳이 있으면 그곳, 없으면 얼굴 모두, 얼굴도 없으면 한가운데.
    private func focusPoints(tapped: CGPoint?, faces: [CGRect]) -> [lb_point] {
        if let tapped { return [lb_point(x: Float(tapped.x), y: Float(tapped.y))] }
        if faces.isEmpty { return [lb_point(x: 0.5, y: 0.5)] }
        return faces.map { lb_point(x: Float($0.midX), y: Float(1 - $0.midY)) }
    }

    /// 얼굴의 크기는 비슷하므로(약 20cm) 가장 큰 얼굴로 거리를 안다. 렌즈 위치보다 정확하다.
    private static func diopters(of faces: [CGRect], in source: Pixels) -> Float? {
        guard let largest = faces.map(\.height).max() else { return nil }
        let share = Float(largest) * Float(source.height) / Float(max(source.width, source.height))
        return share * (36.0 / 35) / 0.2 // 35mm 화각의 긴 변은 1m 앞에서 36/35m다
    }

    // MARK: - 물체

    private struct Subject {
        let width: Int
        let height: Int
        /// 물체는 255, 배경은 0, 머리카락 같은 경계는 그 사이.
        let values: [UInt8]
    }

    /// 초점이 놓인 물체들을 사진에서 따낸다. 비스듬한 물체도 통째로 선명하게 두기 위해서다. 없으면 nil.
    private func findSubject(at points: [lb_point], vision: VNImageRequestHandler) -> Subject? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        guard (try? vision.perform([request])) != nil, let found = request.results?.first else { return nil }
        let instances = Self.instances(at: points, in: found.instanceMask)
        guard !instances.isEmpty,
              let mask = try? found.generateScaledMaskForImage(forInstances: instances, from: vision),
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

    /// 초점 둘레에서 가장 넓은 물체의 번호. 초점이 가장자리에 걸칠 수 있어 둘레의 1/4만 차지해도 고른다.
    private static func instances(at points: [lb_point], in labels: CVPixelBuffer) -> IndexSet {
        var result = IndexSet()
        guard CVPixelBufferGetPixelFormatType(labels) == kCVPixelFormatType_OneComponent8 else { return result }
        CVPixelBufferLockBaseAddress(labels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(labels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(labels) else { return result }
        let width = CVPixelBufferGetWidth(labels), height = CVPixelBufferGetHeight(labels)
        let rowBytes = CVPixelBufferGetBytesPerRow(labels), radius = max(1, max(width, height) / 50)
        for point in points {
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
            if let widest = (1..<256).max(by: { counts[$0] < counts[$1] }), counts[widest] * 4 >= total { result.insert(widest) }
        }
        return result
    }
}
