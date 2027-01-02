import Metal

/// C 엔진의 계산을 GPU로 한다. 계산식은 Engine.metal에 있고 결과는 C와 같다.
/// 앱이 화면에서 사라지면 GPU를 쓸 수 없다. 그럴 때나 오류가 나면 false를 돌려주고, 부른 쪽이 C로 계산한다.
final class GPUEngine: @unchecked Sendable {
    /// GPU를 쓸 수 없는 기기면 nil.
    static let shared = GPUEngine()

    /// Engine.metal의 함수 가운데 lb_gpu와 gr_gpu가 부르는 것.
    private static let kernels = ["blur_shrink", "blur_gather", "blur_blend", "develop_proxy", "develop_shrink", "develop_shrink_veil", "develop_spread",
                                  "develop_tone", "develop_finish"]
    private static let page = Int(GPU_PAGE)

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let pipelines: [String: MTLComputePipelineState]
    private let toning: MTLComputePipelineState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else { return nil }
        func pipeline(_ name: String) -> MTLComputePipelineState? {
            library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
        }
        let made = Self.kernels.compactMap { name in pipeline(name).map { (name, $0) } }
        guard made.count == Self.kernels.count, let toning = pipeline("view_tone") else { return nil }
        self.device = device
        self.queue = queue
        self.toning = toning
        pipelines = Dictionary(uniqueKeysWithValues: made)
    }

    /// C 엔진이 적어 준 일을 차례대로 한꺼번에 계산하고 끝날 때까지 기다린다.
    func run(_ steps: [gpu_step]) -> Bool {
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return false }
        var shared: [UnsafeRawPointer: MTLBuffer] = [:], isReady = true
        for step in steps {
            guard let pipeline = pipelines[String(cString: step.kernel)] else {
                isReady = false
                break
            }
            encoder.setComputePipelineState(pipeline)
            withUnsafeBytes(of: step.memory) { raw in
                for (index, memory) in raw.bindMemory(to: gpu_memory.self).prefix(Int(step.count)).enumerated() {
                    guard let data = memory.data else { continue }
                    if memory.bytes <= 4096, !Self.isShareable(data) { // 작은 값은 명령에 바로 담는다
                        encoder.setBytes(data, length: memory.bytes, index: index)
                    } else if let buffer = shared[data] ?? makeBuffer(memory) {
                        shared[data] = buffer
                        encoder.setBuffer(buffer, offset: 0, index: index)
                    } else {
                        isReady = false
                    }
                }
            }
            dispatch(encoder, pipeline, width: Int(step.width), height: Int(step.height))
        }
        encoder.endEncoding()
        guard isReady else { return false }
        return finish(commands)
    }

    private static func isShareable(_ data: UnsafeRawPointer) -> Bool { Int(bitPattern: data) % page == 0 }

    /// 페이지 단위로 잡은 메모리는 복사하지 않고 함께 쓴다.
    private func makeBuffer(_ memory: gpu_memory) -> MTLBuffer? {
        guard let data = memory.data else { return nil }
        guard Self.isShareable(data) else { return device.makeBuffer(bytes: data, length: memory.bytes) }
        return device.makeBuffer(bytesNoCopy: UnsafeMutableRawPointer(mutating: data), length: (memory.bytes + Self.page - 1) / Self.page * Self.page)
    }

    /// 촬영 화면의 색을 정한 표를 GPU가 읽게 옮긴다.
    func load(_ view: OpaquePointer) -> MTLBuffer? { device.makeBuffer(bytes: UnsafeRawPointer(view), length: gr_view_size()) }

    /// 촬영 화면의 픽셀(RGBA8)을 옮겨 둘 자리.
    func makeBuffer(bytes: Int) -> MTLBuffer? { device.makeBuffer(length: bytes) }

    /// gr_engine.c의 gr_view_run을 대신한다. `pixels`를 바로 고친다.
    func tone(_ pixels: MTLBuffer, width: Int, height: Int, view: MTLBuffer) -> Bool {
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return false }
        var row = Int32(width)
        encoder.setComputePipelineState(toning)
        encoder.setBuffer(view, offset: 0, index: 0)
        encoder.setBuffer(pixels, offset: 0, index: 1)
        encoder.setBytes(&row, length: MemoryLayout<Int32>.size, index: 2)
        dispatch(encoder, toning, width: width, height: height)
        encoder.endEncoding()
        return finish(commands)
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let across = pipeline.threadExecutionWidth
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: across, height: pipeline.maxTotalThreadsPerThreadgroup / across, depth: 1))
    }

    private func finish(_ commands: MTLCommandBuffer) -> Bool {
        commands.commit()
        commands.waitUntilCompleted()
        return commands.status == .completed
    }
}
