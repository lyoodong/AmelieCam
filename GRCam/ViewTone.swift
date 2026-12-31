import Foundation

/// 촬영 화면에 GR의 색과 고른 룩을 입힌다. 색의 계산은 gr_engine.c에 있다.
final class ViewTone: @unchecked Sendable {
    private let lock = NSLock()
    /// 밝기는 아이폰의 자동 노출이 정한 그대로 둔다. 저장하는 사진을 이 화면의 밝기에 맞춘다.
    private var view = gr_view_create(1, nil)
    private var levels: gr_levels?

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
        let width = Int32(pixels.width), height = pixels.height
        lock.lock()
        defer { lock.unlock() }
        guard let view else { return }
        pixels.data.withUnsafeMutableBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            GREngine.parallel(rows: height, band: 128) { gr_view_run(view, base, width, $0, $1) }
        }
    }

    func show(_ look: Look?) {
        lock.lock()
        defer { lock.unlock() }
        gr_view_destroy(view)
        view = gr_view_create(1, look?.pointer)
    }
}
