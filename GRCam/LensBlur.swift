import CoreML
import CoreVideo
import Vision

/// 사진 한 장에서 거리를 추정해 초점 밖을 렌즈처럼 흐린다. `apply`는 한 큐에서만 부른다.
/// 거리는 Depth Anything V2 Small(Apache 2.0)이 추정하고, 흐림은 lens_blur.c와 GPU(Engine.metal)가 계산한다.
final class LensBlur: @unchecked Sendable {
    private static let modelName = "DepthAnythingV2Small1036"
    /// 모델의 고정된 입력 크기. 바꾸려면 Tools/make_depth_model.py로 다시 변환한다.
    /// 세로 사진도 늘려서 넣는다. 여백을 두거나 눕히는 것보다 정확했다.
    private static let inputWidth = 1036, inputHeight = 784

    /// 모델 준비를 시작하고 이 시간(초)이 지나면 사진이 더 기다리지 않는다. 준비될 때까지 찍은 사진은 흐리지 않고 저장한다.
    private static let patience = 10.0
    /// GPU용 준비가 이 시간(초) 안에 끝나지 않으면 멈춘 것으로 보고 CPU용으로 새로 준비한다.
    private static let gpuPatience = 5.0
    /// 뉴럴 엔진용 준비를 이 시간(초)까지 기다리고, 끝나지 않으면 새로 시작한다. 스플래시도 이때까지만 띄운다.
    private static let neuralPatience = 60.0
    /// 앱을 켤 때마다 뉴럴 엔진용 준비를 이만큼까지 시도한다.
    private static let neuralTries = 3
    /// 전에 준비해 둔 뉴럴 엔진용은 금방 불러온다. 이 시간(초)이 지나면 GPU용도 준비한다.
    private static let reloadPatience = 3.0
    /// 뉴럴 엔진의 결과가 이보다 많이 다르면(비율) 쓰지 않는다. 맥에서 제대로 돌 때 0.01쯤 다르다.
    private static let tolerance: Float = 0.05
    /// 뉴럴 엔진을 쓸지 정한 결과. 앱 빌드나 iOS가 바뀌면 다시 정한다.
    private static let decisionKey = "usesNeural"
    /// 이어서 정하지 못한 횟수.
    private static let attemptsKey = "neuralAttempts"
    /// 얼굴이나 물체를 찾는 일을 기다리는 시간(초).
    private static let findingPatience = 5.0

    /// 모델을 돌리는 곳. 값은 EXIF에 남긴다.
    enum Unit: Int {
        case gpu, cpu, neural

        fileprivate var computeUnits: MLComputeUnits {
            switch self {
            case .gpu: .cpuAndGPU
            case .cpu: .cpuOnly
            case .neural: .cpuAndNeuralEngine
            }
        }
    }

    private struct Prepared {
        let model: MLModel
        let unit: Unit
    }

    /// 임시: 뉴럴 엔진을 준비한 결과. EXIF에 남긴다.
    struct NeuralReport {
        /// 준비에 걸린 시간(초). 아직 끝나지 않았으면 -1, 불러오지 못했으면 -2, 여러 번 끝내지 못했거나 전에 쓰지 않기로 해서 건너뛰었으면 -3.
        var seconds = -1.0
        /// 시험 그림을 뉴럴 엔진과 먼저 준비한 모델로 계산한 시간(초), 두 결과가 다른 정도(비율). 전에 확인해서 견주지 않았으면 모두 0이다.
        var pace = 0.0, firstPace = 0.0
        var difference: Float = 0
    }

    /// 모델이 하나라도 준비되면 끝난다.
    private let preparing = DispatchGroup()
    /// 뉴럴 엔진을 쓸지 정하거나 시도를 모두 마치면 끝난다.
    private let settling = DispatchGroup()
    /// 전에 정한 결과. 새로 깔거나 업데이트한 뒤 첫 실행이면 nil.
    private let decision: Bool?
    /// 뉴럴 엔진용을 준비하는 동안 스플래시를 띄워야 하면 true. 세 번 이어서 끝내지 못했으면 띄우지 않고 뒤에서만 준비한다.
    let needsSplash: Bool
    private let attempts: Int
    private let start = DispatchTime.now()
    private let lock = NSLock()
    // 아래는 잠근 채로 읽고 쓴다.
    private var prepared: Prepared?
    private var preparedAfter = -1.0
    private var neural = NeuralReport()
    private var settled = false

    /// 여러 번 시작한 준비가 함께 끝나도 견주는 일은 하나씩 한다.
    private let judgingQueue = DispatchQueue(label: "camera.judge", qos: .userInitiated)
    /// 얼굴과 물체는 한 번에 하나씩 찾는다.
    private let findingQueue = DispatchQueue(label: "camera.find", qos: .userInitiated)
    /// 제때 끝나지 않아 아직 돌고 있는 찾기. `apply`에서만 쓴다.
    private var late: DispatchWorkItem?

    /// 거리는 한 번에 하나씩 추정한다.
    private let estimatingQueue = DispatchQueue(label: "camera.depth", qos: .userInitiated)
    /// 촬영 화면에서 거리를 미리 구한다. 뉴럴 엔진을 쓸 때만 한다. GPU로 하면 촬영 화면이 끊긴다.
    private(set) var ahead: DepthAhead!

    /// 첫 사진이 늦지 않게 모델을 바로 준비한다. 오래 걸리거나 끝나지 않아도 사진 저장을 막지 않게 따로 돌린다.
    /// 전에 확인한 뉴럴 엔진은 바로 불러온다. 처음이면 결과를 견줄 GPU용과 함께 준비하고, 뉴럴 엔진이 끝나지 않으면 GPU용을 쓴다.
    init() {
        decision = BuildMemory.value(Self.decisionKey)
        attempts = BuildMemory.value(Self.attemptsKey) ?? 0
        needsSplash = decision == nil && attempts < 3
        ahead = DepthAhead(queue: estimatingQueue, makeInput: { [unowned self] in
            current?.unit == .neural ? Self.makeInput() : nil
        }, estimate: { [unowned self] input in
            guard let current, current.unit == .neural else { return nil }
            return Self.predict(input, with: current.model)
        })
        preparing.enter()
        settling.enter()
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async { [self] in
            if decision == true { _ = preparing.wait(timeout: start + Self.reloadPatience) }
            if current == nil { prepareSpare() }
        }
        queue.async { [self] in
            prepareNeural()
            settling.leave()
        }
    }

    private var current: Prepared? {
        lock.lock()
        defer { lock.unlock() }
        return prepared
    }

    private var isSettled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return settled
    }

    /// 임시: 첫 모델을 준비하는 데 걸린 시간(초, 아직이면 -1), 지금 모델을 돌리는 곳, 뉴럴 엔진을 준비한 결과.
    var status: (seconds: Double, unit: Unit?, neural: NeuralReport) {
        lock.lock()
        defer { lock.unlock() }
        return (preparedAfter, prepared?.unit, neural)
    }

    /// 뉴럴 엔진을 쓸지 정하거나 기다릴 시간이 지나면 메인 큐에서 한 번 부른다.
    func whenSettled(_ action: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            _ = settling.wait(timeout: start + Self.neuralPatience)
            DispatchQueue.main.async { action() }
        }
    }

    private func waitForModel() -> Bool { preparing.wait(timeout: start + Self.patience) == .success }

    /// GPU용을 준비한다. 오류로 끝나면 한 번 더 불러오고, 멈추면 그대로 두고 CPU용을 준비한다. CPU는 느리지만 기기에 맞게 바꾸는 일이 거의 없다.
    private func prepareSpare() {
        let gpu = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: gpu) { [self] in
            if !prepare(.gpu) { _ = prepare(.gpu) }
        }
        _ = gpu.wait(timeout: .now() + Self.gpuPatience)
        if current == nil { _ = prepare(.cpu) }
    }

    private func prepare(_ unit: Unit) -> Bool {
        guard let loaded = Self.load(unit) else { return false }
        lock.lock()
        defer { lock.unlock() }
        if prepared == nil { use(loaded) }
        return true
    }

    /// 잠근 채로 부른다.
    private func use(_ loaded: Prepared) {
        let isFirst = preparedAfter < 0
        prepared = loaded
        guard isFirst else { return }
        preparedAfter = Self.seconds(since: start)
        preparing.leave()
    }

    /// 뉴럴 엔진용을 준비한다. 1분 안에 끝나지 않거나 불러오지 못하면 다시 시도한다.
    /// 앱을 새로 깐 뒤에는 아이폰이 모델을 뉴럴 엔진에 맞게 바꾸느라 시간이 걸린다. 한번 바꾼 것은 금방 불러온다.
    private func prepareNeural() {
        // 앱을 여섯 번 켜도 끝내지 못했으면 준비가 앱을 끄는 것일 수도 있으므로 이 빌드에서는 더 하지 않는다.
        guard decision != false, attempts < 6 else { return report(NeuralReport(seconds: -3)) }
        if decision == nil { BuildMemory.save(attempts + 1, for: Self.attemptsKey) }

        // 물체 찾기도 뉴럴 엔진을 쓰고, 기기에 맞게 바꾸는 일은 한 번에 하나씩만 된다. 사진이 그 줄에 서지 않게 처음에는 물체 찾기를 먼저 준비한다.
        let warming = DispatchWorkItem {
            guard let sample = Self.makeSample() else { return }
            try? VNImageRequestHandler(cvPixelBuffer: sample, options: [:]).perform([VNGenerateForegroundInstanceMaskRequest()])
        }
        if decision == nil {
            findingQueue.async(execute: warming)
            _ = warming.wait(timeout: start + Self.neuralPatience / 2)
        }
        for index in 0..<Self.neuralTries {
            let attempt = DispatchGroup()
            DispatchQueue.global(qos: .userInitiated).async(group: attempt) { [self] in tryNeural() }
            // 멈춘 준비는 취소할 수 없어 그대로 두고 새로 시작한다. 먼저 끝난 것을 쓴다.
            let limit = index == 0 ? start + Self.neuralPatience : .now() + Self.neuralPatience
            let isFinished = attempt.wait(timeout: limit) == .success
            if isSettled { break }
            if isFinished { Thread.sleep(forTimeInterval: 1) } // 오류로 바로 끝났다
        }
        if decision == true { findingQueue.async(execute: warming) }
    }

    /// 뉴럴 엔진용을 불러온다. 처음이면 먼저 준비한 모델보다 빠르고 결과가 같을 때만 쓰고, 그 결과를 저장해 다음부터는 견주지 않는다.
    private func tryNeural() {
        let begun = DispatchTime.now()
        guard let loaded = Self.load(.neural) else { return report(NeuralReport(seconds: -2)) }
        var result = NeuralReport(seconds: Self.seconds(since: begun))
        judgingQueue.sync {
            guard !isSettled else { return }
            var isGood = true
            if decision == nil {
                preparing.wait()
                // 처음 한 번은 느릴 수 있어 두 번 재서 빠른 쪽을 본다.
                guard let sample = Self.makeSample(), let first = current,
                      let found = Self.measure(sample, with: loaded.model), let again = Self.measure(sample, with: loaded.model),
                      let expected = Self.measure(sample, with: first.model) else { return report(NeuralReport(seconds: -2)) }
                result.pace = min(found.seconds, again.seconds)
                result.firstPace = expected.seconds
                result.difference = found.depth.difference(from: expected.depth)
                isGood = result.pace < result.firstPace && result.difference < Self.tolerance
                BuildMemory.save(isGood, for: Self.decisionKey)
                UserDefaults.standard.removeObject(forKey: Self.attemptsKey)
            }
            lock.lock()
            defer { lock.unlock() }
            neural = result
            if isGood { use(loaded) }
            settled = true
        }
    }

    private func report(_ result: NeuralReport) {
        lock.lock()
        defer { lock.unlock() }
        neural = result
    }

    /// 모델을 불러와 빈 그림으로 한 번 계산해 본다. 처음 계산할 때 마저 하는 준비도 여기서 끝난다.
    private static func load(_ unit: Unit) -> Prepared? {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = unit.computeUnits
        guard let url = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc"),
              let model = try? MLModel(contentsOf: url, configuration: configuration),
              let blank = makeInput(), predict(blank, with: model) != nil else { return nil }
        return Prepared(model: model, unit: unit)
    }

    private static func measure(_ input: CVPixelBuffer, with model: MLModel) -> (depth: Depth, seconds: Double)? {
        let begun = DispatchTime.now()
        return predict(input, with: model).map { ($0, seconds(since: begun)) }
    }

    private static func seconds(since time: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - time.uptimeNanoseconds) / 1e9
    }

    /// 선명해야 하는 곳과 그곳까지의 거리.
    struct Focus {
        /// 똑바로 세운 사진 속 0~1 좌표(좌상단 원점). 얼굴이 여럿이면 모두 넣는다.
        var points: [CGPoint]
        /// 그 가운데 가장 가까운 곳까지의 거리(m)의 역수.
        var diopters: Float
    }

    /// 흐린 사진과, 실제로 쓴 초점.
    struct Blurred {
        var pixels: LinearPixels
        var focus: Focus
        var usesGPU: Bool
        /// 임시: 거리를 어떻게 구했는지.
        var report: DepthAhead.Report
    }

    /// 똑바로 세운 사진의 초점 밖을 흐린다. `strength`는 흐림의 세기(1이면 35mm f/1.0).
    /// 셀카면 `selfie`에 눌러서 초점을 맞췄는지를 넣는다. 얼굴을 찾아 초점과 거리를 다시 정한다.
    /// `shot`은 찍는 순간에 미리 구해 둔 거리다. 거리를 추정하지 못하면 nil.
    func apply(to source: LinearPixels, gain: Float, focus asked: Focus, strength: Float, framing: Framing, ahead shot: DepthAhead.Shot?,
               selfie: Bool?) -> Blurred? {
        DevelopStep.enter(.depth)
        // 거리와 물체는 사람이 보는 것과 같은 밝기의 그림에서 찾는다.
        let shown = GREngine.proxy(of: source, gain: gain)
        let vision = shown.makeImage().map { VNImageRequestHandler(cgImage: $0, options: [:]) }
        func points(_ focus: Focus) -> [lb_point] { focus.points.map { lb_point(x: Float($0.x), y: Float($0.y)) } }
        func find(_ points: [lb_point]) -> Later<Subject?> { Later { [self] in vision.flatMap { findSubject(at: points, vision: $0) } } }

        // 물체를 찾는 동안 거리를 사진에 맞추고 흐림을 준비한다. 셀카는 얼굴부터 찾아야 하고, 그러려면 거리를 알아야 한다.
        let early = selfie == nil ? find(points(asked)) : nil
        let taken = shot.flatMap { ahead.take($0, for: shown, framing: framing) }
        guard let depth = taken?.depth ?? estimateDepth(of: shown) else { return nil }
        var focus = asked
        if let selfie, let vision {
            DevelopStep.enter(.subject)
            focus = focusOnFaces(asked, isTapped: selfie, focal: framing.focal, isPortrait: source.height > source.width, depth: depth, vision: vision)
        }
        let finding = early ?? find(points(focus))

        DevelopStep.enter(.blur)
        var result = LinearPixels(width: source.width, height: source.height), usesGPU = false
        let succeeded = depth.values.withUnsafeBufferPointer { map in
            source.data.withUnsafeBytes { input in
                result.data.withUnsafeMutableBytes { output -> Bool in
                    guard let job = lb_create(input.bindMemory(to: UInt16.self).baseAddress, Int32(source.width), Int32(source.height),
                                              map.baseAddress, Int32(depth.width), Int32(depth.height), strength,
                                              output.bindMemory(to: UInt16.self).baseAddress) else { return false }
                    defer { lb_destroy(job) }
                    func run(_ passes: Range<Int32>) -> Bool {
                        GREngine.run(passes, band: 16, rows: { lb_pass_rows(job, $0) }, steps: { lb_gpu(job, $0, $1) }, c: { lb_run(job, $0, $1, $2) })
                    }
                    let aiming = lb_aim_pass()
                    _ = run(0..<aiming)
                    DevelopStep.enter(.subject)
                    let subject = finding.value
                    DevelopStep.enter(.blur)
                    // C가 흐림을 다 계산할 때까지 물체 그림을 읽으므로, 그동안 메모리를 붙잡아 둔다.
                    return (subject?.values ?? []).withUnsafeBufferPointer { mask in
                        let points = points(focus)
                        guard lb_aim(job, points, Int32(points.count), focus.diopters, subject == nil ? nil : mask.baseAddress,
                                     Int32(subject?.width ?? 0), Int32(subject?.height ?? 0)) != 0 else { return false }
                        usesGPU = run(aiming..<lb_pass_count())
                        return true
                    }
                }
            }
        }
        return succeeded ? Blurred(pixels: result, focus: focus, usesGPU: usesGPU, report: taken?.report ?? DepthAhead.Report()) : nil
    }

    // MARK: - 거리

    /// 사진에서 거리를 구한다. 촬영 화면에서 구하던 것이 있으면 끝날 때까지 기다린다.
    private func estimateDepth(of source: Pixels) -> Depth? { estimatingQueue.sync { estimate(from: source) } }

    private func estimate(from source: Pixels) -> Depth? {
        guard waitForModel(), let current, let input = modelInput(from: source) else { return nil }
        if let depth = Self.predict(input, with: current.model) { return depth }
        // 뉴럴 엔진이 계산하지 못하면 GPU로 돌아간다.
        guard current.unit == .neural, let spare = Self.load(.gpu) else { return nil }
        lock.lock()
        prepared = spare
        lock.unlock()
        return Self.predict(input, with: spare.model)
    }

    private static func predict(_ input: CVPixelBuffer, with model: MLModel) -> Depth? {
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)]),
              let output = try? model.prediction(from: features), let map = output.featureValue(for: "depth")?.imageBufferValue,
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

    /// 시험 그림. 아래로 갈수록 밝아지는 바둑판 바닥 앞에 파란 상자가 있다.
    private static func makeSample() -> CVPixelBuffer? {
        guard let buffer = makeInput() else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer), width = inputWidth, height = inputHeight
        for y in 0..<height {
            let row = (base + y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let isBox = x > width * 3 / 8 && x < width * 5 / 8 && y > height / 4 && y < height * 3 / 4
                let floor = UInt8(60 + y * 140 / height + (x * 8 / width + y * 8 / height) % 2 * 30)
                row[x * 4] = isBox ? 170 : floor
                row[x * 4 + 1] = isBox ? 60 : floor
                row[x * 4 + 2] = isBox ? 40 : floor
                row[x * 4 + 3] = 255
            }
        }
        return buffer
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
            GREngine.parallel(rows: Self.inputHeight, band: 49) {
                lb_shrink(raw.bindMemory(to: UInt8.self).baseAddress, Int32(source.width), Int32(source.height),
                          base.assumingMemoryBound(to: UInt8.self), Int32(CVPixelBufferGetBytesPerRow(buffer)),
                          Int32(Self.inputWidth), Int32(Self.inputHeight), $0, $1)
            }
        }
        return buffer
    }

    // MARK: - 얼굴과 물체 찾기

    /// 제때 찾기를 마쳤으면 true. 아이폰이 다른 모델을 뉴럴 엔진에 맞게 바꾸는 동안에는 찾기가 끝없이 기다릴 수 있다.
    /// 그때는 찾지 않고 넘어가 저장을 막지 않는다. 막힌 찾기가 풀릴 때까지는 다음 사진도 기다리지 않는다.
    private func perform(_ request: VNRequest, on vision: VNImageRequestHandler) -> Bool {
        if let late, late.wait(timeout: .now()) == .timedOut { return false }
        late = nil
        let finding = DispatchWorkItem { try? vision.perform([request]) }
        findingQueue.async(execute: finding)
        guard finding.wait(timeout: .now() + Self.findingPatience) == .timedOut else { return true }
        finding.cancel()
        request.cancel()
        late = finding
        return false
    }

    // MARK: - 얼굴

    /// 얼굴 찾기를 한 번 돌려 둔다. 아이폰은 처음 쓸 때만 기기에 맞게 준비하는데, 맥에서는 25초가 걸려 첫 셀카가 그만큼 늦어질 수 있다.
    func prepareFaces() {
        DispatchQueue.global(qos: .utility).async {
            guard let sample = Self.makeSample() else { return }
            try? VNImageRequestHandler(cvPixelBuffer: sample, options: [:]).perform([VNDetectFaceRectanglesRequest()])
        }
    }

    /// 어른 얼굴의 폭(m). 사람마다 1할쯤 다르다.
    private static let faceWidth: CGFloat = 0.15

    /// 셀카에서는 얼굴에 초점을 맞춘다. 앞면 카메라의 렌즈 위치로는 거리를 알 수 없어, 얼굴이 크게 찍힐수록 가깝다고 보고 잰다.
    /// 다른 곳을 눌렀으면 그곳을 그대로 두고 거리만 얼굴과 견줘 정한다. 얼굴이 없으면 받은 초점을 그대로 쓴다.
    private func focusOnFaces(_ asked: Focus, isTapped: Bool, focal: FocalLength, isPortrait: Bool, depth: Depth,
                              vision: VNImageRequestHandler) -> Focus {
        let request = VNDetectFaceRectanglesRequest()
        guard perform(request, on: vision), let faces = request.results,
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
        guard perform(request, on: vision), let found = request.results?.first else { return nil }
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
