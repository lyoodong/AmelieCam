import CoreGraphics
import Foundation

/// 줄 사이 여백이 없는 RGBA8(sRGB) 픽셀.
struct Pixels {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    let width: Int
    let height: Int
    var data: Data

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        data = Data(count: width * height * 4)
    }

    func makeImage() -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: Self.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// 톤을 입히기 전, 빛의 양 그대로인 픽셀. 줄 사이 여백이 없는 RGBA 16비트 실수(선형 sRGB)다.
struct LinearPixels {
    static let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    let width: Int
    let height: Int
    var data: Data

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        data = Data(count: width * height * 8)
    }

    /// 화면과 밝기를 맞추려고 초록의 중간값과 상위 1% 값을 어림한다.
    var levels: gr_levels {
        let greens: [Float] = data.withUnsafeBytes { raw -> [Float] in
            let values = raw.bindMemory(to: Float16.self), step = max(1, width * height / 4096)
            return stride(from: 0, to: width * height, by: step).map { Float(values[$0 * 4 + 1]) }
        }.sorted()
        guard !greens.isEmpty else { return gr_levels(middle: 0, high: 0) }
        return gr_levels(middle: greens[greens.count / 2], high: greens[greens.count * 99 / 100])
    }
}

/// gr_engine.c 래퍼. 색과 HDF의 계산은 모두 C 엔진에 있고 여기서는 행 단위 병렬 실행만 맡는다.
enum GREngine {
    /// HDF와 리코의 색, 입자, 룩을 입힌다.
    static func develop(_ source: LinearPixels, exposure: gr_exposure, hdf: Float, grain: Float, look: Look?) -> Pixels? {
        var result = Pixels(width: source.width, height: source.height)
        defer { withExtendedLifetime(look) {} } // 엔진이 포인터를 들고 있으므로 끝날 때까지 지워지지 않게 붙잡는다
        let succeeded = source.data.withUnsafeBytes { input in
            result.data.withUnsafeMutableBytes { output -> Bool in
                guard let job = gr_create(input.bindMemory(to: UInt16.self).baseAddress, Int32(source.width), Int32(source.height),
                                          gr_settings(gain: exposure.gain, shoulder: exposure.shoulder, hdf: hdf, sharpen: -1, grain: grain, look: look?.pointer),
                                          output.bindMemory(to: UInt8.self).baseAddress) else { return false }
                defer { gr_destroy(job) }
                for pass in 0..<gr_pass_count() {
                    parallel(rows: Int(gr_pass_rows(job, pass)), band: 32) { gr_run(job, pass, $0, $1) }
                }
                return true
            }
        }
        return succeeded ? result : nil
    }

    /// 거리와 물체를 찾는 데 쓰는 그림. HDF 없이 색만 입힌다.
    static func proxy(of source: LinearPixels, gain: Float) -> Pixels {
        var result = Pixels(width: source.width, height: source.height)
        source.data.withUnsafeBytes { input in
            result.data.withUnsafeMutableBytes { output in
                let from = input.bindMemory(to: UInt16.self).baseAddress, to = output.bindMemory(to: UInt8.self).baseAddress
                parallel(rows: source.height, band: 64) { gr_proxy(from, Int32(source.width), gain, to, $0, $1) }
            }
        }
        return result
    }

    /// 행을 `band`개씩 묶어 여러 코어에서 나눠 돌린다.
    static func parallel(rows: Int, band: Int, _ body: (Int32, Int32) -> Void) {
        guard rows > 0 else { return }
        DispatchQueue.concurrentPerform(iterations: (rows + band - 1) / band) { index in
            body(Int32(index * band), Int32(min(rows, (index + 1) * band)))
        }
    }
}
