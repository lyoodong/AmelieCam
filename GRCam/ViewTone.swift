import Foundation

/// 촬영 화면에 GR의 색과 고른 룩을 입힌다. 색의 계산은 gr_engine.c에 있다.
final class ViewTone: @unchecked Sendable {
    /// 영상의 빛에 곱하는 값. 아이폰은 영상의 밝기를 장면마다 다르게 바꿔서 저장하는 사진과 늘 같게 맞출 수는 없다.
    /// 아이폰 15 프로로 찍은 14장의 평균이고, 장면에 따라 사진이 화면보다 두 배쯤 밝거나 어둡다.
    private static let gain: Float = 1.46

    private let lock = NSLock()
    private var view = gr_view_create(gain * LinearPhoto.rawBrightness, nil)
    private var middle: Float?

    deinit { gr_view_destroy(view) }

    /// 마지막으로 잰 영상의 빛의 양(0~1)의 중간값.
    var light: Float? {
        lock.lock()
        defer { lock.unlock() }
        return middle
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
        middle = gr_light(greens[greens.count / 2])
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
        view = gr_view_create(Self.gain * LinearPhoto.rawBrightness, look?.pointer)
    }
}
