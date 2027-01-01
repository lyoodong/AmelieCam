import Metal

/// C 엔진에서 가장 무거운 두 가지, 흐림 모으기와 촬영 화면의 색을 GPU로 계산한다. 계산식은 Engine.metal에 있고 결과는 C와 같다.
/// 앱이 화면에서 사라지면 GPU를 쓸 수 없다. 그럴 때나 오류가 나면 false를 돌려주고, 부른 쪽이 C로 계산한다.
final class GPUEngine: @unchecked Sendable {
    /// GPU를 쓸 수 없는 기기면 nil.
    static let shared = GPUEngine()

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let gathering: MTLComputePipelineState
    private let toning: MTLComputePipelineState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let gather = library.makeFunction(name: "gather"), let tone = library.makeFunction(name: "view_tone"),
              let gathering = try? device.makeComputePipelineState(function: gather),
              let toning = try? device.makeComputePipelineState(function: tone) else { return nil }
        self.device = device
        self.queue = queue
        self.gathering = gathering
        self.toning = toning
    }

    /// lens_blur.c의 모으기 패스를 대신한다.
    func gather(_ job: OpaquePointer) -> Bool {
        let data = lb_gather_data(job)
        guard let planes = device.makeBuffer(bytesNoCopy: data.planes.data, length: data.planes.bytes),
              let blurred = device.makeBuffer(bytesNoCopy: data.blurred.data, length: data.blurred.bytes),
              let shape = copy(data.shape.data, data.shape.bytes), let reach = copy(data.reach.data, data.reach.bytes),
              let offsets = copy(data.offsets.data, data.offsets.bytes) else { return false }
        return run(gathering, [shape, planes, reach, offsets, blurred], width: Int(data.width), height: Int(data.height))
    }

    /// 촬영 화면의 색을 정한 표를 GPU가 읽게 옮긴다.
    func load(_ view: OpaquePointer) -> MTLBuffer? { copy(UnsafeRawPointer(view), gr_view_size()) }

    /// 촬영 화면의 픽셀(RGBA8)을 옮겨 둘 자리.
    func makeBuffer(bytes: Int) -> MTLBuffer? { device.makeBuffer(length: bytes) }

    /// gr_engine.c의 gr_view_run을 대신한다. `pixels`를 바로 고친다.
    func tone(_ pixels: MTLBuffer, width: Int, height: Int, view: MTLBuffer) -> Bool {
        var row = Int32(width)
        guard let row = copy(&row, MemoryLayout<Int32>.size) else { return false }
        return run(toning, [view, pixels, row], width: width, height: height)
    }

    private func copy(_ data: UnsafeRawPointer, _ bytes: Int) -> MTLBuffer? { device.makeBuffer(bytes: data, length: bytes) }

    private func run(_ pipeline: MTLComputePipelineState, _ buffers: [MTLBuffer], width: Int, height: Int) -> Bool {
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return false }
        encoder.setComputePipelineState(pipeline)
        for (index, buffer) in buffers.enumerated() { encoder.setBuffer(buffer, offset: 0, index: index) }
        let across = pipeline.threadExecutionWidth
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: across, height: pipeline.maxTotalThreadsPerThreadgroup / across, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        return commands.status == .completed
    }
}
