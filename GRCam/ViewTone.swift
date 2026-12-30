import Foundation

/// 촬영 화면에 GR의 색과 고른 룩을 입힌다. 색의 계산은 gr_engine.c에 있다.
/// 아이폰 영상과 RAW는 밝기의 기준이 달라, 찍을 때마다 저장한 사진과 같은 밝기로 보이게 맞춰 간다.
final class ViewTone: @unchecked Sendable {
    private static let gainKey = "viewGain"
    private static let gainRange: ClosedRange<Float> = 0.2...4

    private let lock = NSLock()
    /// 영상의 빛에 곱하는 값. 저장하는 사진에만 더 곱하는 rawBrightness는 빼고 배운다.
    private var gain: Float
    /// 한 장이라도 찍어 밝기를 맞췄으면 true.
    private var isLearned: Bool
    private var look: Look?
    private var view: OpaquePointer?
    private var middle: Float?

    init() {
        let saved = UserDefaults.standard.object(forKey: Self.gainKey) as? Float
        gain = saved ?? 1
        isLearned = saved != nil
        view = gr_view_create(gain * LinearPhoto.rawBrightness, nil)
    }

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
        self.look = look
        rebuild()
    }

    /// 잠근 채로 부른다.
    private func rebuild() {
        gr_view_destroy(view)
        view = gr_view_create(gain * LinearPhoto.rawBrightness, look?.pointer)
    }

    /// 찍는 순간 영상의 빛 `view`와 기준 노출만 맞춘 사진의 빛 `photo`를 견줘 다음 화면의 밝기를 정한다.
    /// 너무 어둡거나 하얗게 날아간 장면에서는 비율을 믿을 수 없어 배우지 않는다.
    func learn(view seen: Float, photo: Float) {
        guard seen > 0.003, seen < 0.8, photo > 0 else { return }
        let target = min(max(photo / seen, Self.gainRange.lowerBound), Self.gainRange.upperBound)
        lock.lock()
        defer { lock.unlock() }
        // 한 장에 크게 흔들리지 않게 지금 값과 반씩 섞는다.
        gain = isLearned ? (gain * target).squareRoot() : target
        isLearned = true
        rebuild()
        UserDefaults.standard.set(gain, forKey: Self.gainKey)
    }
}
