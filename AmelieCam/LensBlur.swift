import CoreML
import CoreVideo
import Vision

/// 사진 한 장에서 거리를 추정해 초점 밖을 렌즈처럼 흐린다. 한 큐에서만 쓴다.
/// 거리는 Depth Anything V2 Small(Apache 2.0)이 추정하고, 흐림은 lens_blur.c가 계산한다.
final class LensBlur {
    private static let modelName = "DepthAnythingV2SmallF16P8"
    /// 모델의 고정된 입력 크기. 세로 사진도 늘려서 넣는다. 여백을 두거나 눕히는 것보다 정확했다.
    private static let inputWidth = 518, inputHeight = 392

    private lazy var model: MLModel? = {
        guard let url = Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc") else { return nil }
        return try? MLModel(contentsOf: url)
    }()

    /// 모델을 미리 불러온다.
    func prepare() { _ = model }

    /// `focus`는 눌러서 초점을 맞춘 곳(0~1, 좌상단 원점). 거리를 추정하지 못하면 nil.
    func apply(to source: Pixels, focus: CGPoint?, colorSpace: CGColorSpace) -> Pixels? {
        guard let depth = estimateDepth(of: source) else { return nil }
        let points = focusPoints(in: source, tapped: focus, colorSpace: colorSpace)
        var result = Pixels(width: source.width, height: source.height)
        let succeeded = source.data.withUnsafeBytes { input in
            result.data.withUnsafeMutableBytes { output -> Bool in
                guard let job = lb_create(input.bindMemory(to: UInt8.self).baseAddress, Int32(source.width), Int32(source.height),
                                          depth.values, Int32(depth.width), Int32(depth.height),
                                          points, Int32(points.count),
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

    /// 누른 곳이 있으면 그곳, 없으면 얼굴들, 얼굴도 없으면 한가운데.
    /// 얼굴이 여럿이면 모두 선명하게 둔다. 멀리 지나가는 사람은 뺀다.
    private func focusPoints(in source: Pixels, tapped: CGPoint?, colorSpace: CGColorSpace) -> [lb_point] {
        if let tapped { return [lb_point(x: Float(tapped.x), y: Float(tapped.y))] }
        var faces: [CGRect] = []
        if let image = source.makeImage(colorSpace: colorSpace) {
            let request = VNDetectFaceRectanglesRequest()
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            faces = (request.results ?? []).map(\.boundingBox)
        }
        let largest = faces.map(\.height).max() ?? 0
        let points = faces.filter { $0.height > 0.04 && $0.height > largest * 0.4 }
            .map { lb_point(x: Float($0.midX), y: Float(1 - $0.midY)) } // Vision은 원점이 좌하단이다
        return points.isEmpty ? [lb_point(x: 0.5, y: 0.5)] : points
    }
}
