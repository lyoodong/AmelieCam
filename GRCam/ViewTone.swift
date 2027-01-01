import Metal

/// 촬영 화면에 GR의 색과 고른 룩을 입힌다. 프레임마다 하는 일이라 GPU로 계산하고, GPU를 쓸 수 없을 때만 gr_engine.c로 계산한다.
final class ViewTone: @unchecked Sendable {
    private let lock = NSLock()
    /// 아이폰이 처리한 영상을 저장 사진의 GR 톤에 가깝게 보여 주는 값. 저장본과 프리뷰 3쌍을 맞춰서 정했다.
    /// 아이폰이 밝게 보여 주는 영상을 저장 사진만큼 눌러(gain) 밝은 곳을 담고(shoulder) 그림자를 살짝 든다(fade). 똑같지는 않고 근사치다.
    static let gain: Float = 0.83
    static let shoulder: Float = 0.95
    static let fade: Float = 0.06

    private var view = gr_view_create(gain, shoulder, fade, nil)
    private var levels: gr_levels?
    /// GPU에 옮긴 view와 프레임. view가 바뀌면 table을 비워 다시 옮긴다.
    private var table: MTLBuffer?
    private var canvas: MTLBuffer?

    deinit { gr_view_destroy(view) }

    /// 마지막 영상의 빛의 양(0~1). 사진의 `LinearPixels.levels`와 같은 방법으로 잰다.
    var light: gr_levels? {
        lock.lock()
        defer { lock.unlock() }
        return levels
    }

    /// 색을 입히기 전의 영상에서 빛의 양을 잰다.
    func measure(_ pixels: Pixels) {
        let count = pixels.width * pixels.height
        guard count > 0 else { return }
        let greens: [UInt8] = pixels.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [UInt8] in
            stride(from: 0, to: count, by: max(1, count / 2048)).map { raw[$0 * 4 + 1] }
        }.sorted()
        lock.lock()
        defer { lock.unlock() }
        levels = gr_levels(middle: gr_light(greens[greens.count / 2]), high: gr_light(greens[greens.count * 99 / 100]))
    }

    func apply(to pixels: inout Pixels) {
        let width = pixels.width, height = pixels.height
        lock.lock()
        defer { lock.unlock() }
        guard let view else { return }
        pixels.data.withUnsafeMutableBytes { raw in
            if applyOnGPU(to: raw, width: width, height: height, view: view) { return }
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            GREngine.parallel(rows: height, band: 128) { gr_view_run(view, base, Int32(width), $0, $1) }
        }
    }

    /// 잠근 채로 부른다. GPU로 계산했으면 true.
    private func applyOnGPU(to pixels: UnsafeMutableRawBufferPointer, width: Int, height: Int, view: OpaquePointer) -> Bool {
        guard let gpu = GPUEngine.shared, let base = pixels.baseAddress else { return false }
        if table == nil { table = gpu.load(view) }
        if canvas?.length != pixels.count { canvas = gpu.makeBuffer(bytes: pixels.count) }
        guard let table, let canvas else { return false }
        canvas.contents().copyMemory(from: base, byteCount: pixels.count)
        guard gpu.tone(canvas, width: width, height: height, view: table) else { return false }
        base.copyMemory(from: canvas.contents(), byteCount: pixels.count)
        return true
    }

    func show(_ look: Look?) {
        lock.lock()
        defer { lock.unlock() }
        gr_view_destroy(view)
        view = gr_view_create(Self.gain, Self.shoulder, Self.fade, look?.pointer)
        table = nil
    }
}
