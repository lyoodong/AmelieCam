import CoreGraphics
import Foundation

private extension Data {
    /// C와 GPU가 복사하지 않고 함께 읽고 쓰는 메모리. 처음 값은 정해져 있지 않다.
    static func shared(_ bytes: Int) -> Data {
        guard let memory = gpu_pages(bytes) else { return Data(count: bytes) }
        return Data(bytesNoCopy: memory, count: bytes, deallocator: .free)
    }
}

/// 줄 사이 여백이 없는 RGBA8 픽셀. 저장하는 사진은 sRGB이고, 촬영 화면은 아이폰의 색을 잃지 않게 Display P3다.
struct Pixels {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let viewColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    let width: Int
    let height: Int
    var data: Data

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        data = .shared(width * height * 4)
    }

    func makeImage(in colorSpace: CGColorSpace = Pixels.colorSpace) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// 빛의 양(0~1)으로 바꾼 초록의 중간값과 상위 1%. `LinearPixels.levels`와 같은 방법으로 잰다.
    var levels: gr_levels {
        let count = width * height
        guard count > 0 else { return gr_levels(middle: 0, high: 0) }
        let greens: [UInt8] = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [UInt8] in
            stride(from: 0, to: count, by: max(1, count / 2048)).map { raw[$0 * 4 + 1] }
        }.sorted()
        func light(_ value: UInt8) -> Float {
            let v = Float(value) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return gr_levels(middle: light(greens[greens.count / 2]), high: light(greens[greens.count * 99 / 100]))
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
        data = .shared(width * height * 8)
    }

    /// 두 사진이 화소마다 다른 정도. 0이면 같고 0.01이면 밝기의 1%만큼 다르다. 숫자가 아닌 값이 섞였으면 무한대다.
    func difference(from other: LinearPixels) -> Double {
        guard data.count == other.data.count else { return .infinity }
        var apart = 0.0, total = 0.0
        data.withUnsafeBytes { raw in
            other.data.withUnsafeBytes { otherRaw in
                let values = raw.bindMemory(to: Float16.self), others = otherRaw.bindMemory(to: Float16.self)
                for i in 0..<values.count where i % 4 != 3 {
                    let value = Float(values[i]), expected = Float(others[i])
                    apart += Double(abs(value - expected))
                    total += Double(abs(expected))
                }
            }
        }
        let result = apart / total
        return result.isFinite ? result : .infinity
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

/// C 엔진을 실행한다. 계산은 모두 C 엔진과 Engine.metal에 있고 여기서는 GPU에 맡기거나 여러 코어에서 나눠 돌리기만 한다.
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
                run(0..<gr_pass_count(), band: 32, rows: { gr_pass_rows(job, $0) }, steps: { gr_gpu(job, $0, $1) }, c: { gr_run(job, $0, $1, $2) })
                return true
            }
        }
        return succeeded ? result : nil
    }

    /// C 엔진의 패스를 차례로 실행한다. GPU로 할 수 있는 패스는 이어지는 것끼리 한꺼번에 맡기고, GPU를 쓸 수 없으면 C로 계산한다.
    private static func run(_ passes: Range<Int32>, band: Int, rows: (Int32) -> Int32, steps: (Int32, UnsafeMutablePointer<gpu_step>) -> Int32,
                            c: (Int32, Int32, Int32) -> Void) {
        var waiting: [(pass: Int32, steps: [gpu_step])] = []
        func runInC(_ pass: Int32) {
            let count = Int(rows(pass))
            parallel(rows: count, band: count < 128 ? 1 : band) { c(pass, $0, $1) }
        }
        func flush() {
            guard !waiting.isEmpty else { return }
            if GPUEngine.shared?.run(waiting.flatMap(\.steps)) != true { waiting.forEach { runInC($0.pass) } }
            waiting = []
        }
        for pass in passes {
            let made = [gpu_step](unsafeUninitializedCapacity: Int(GPU_STEP_LIMIT)) { $1 = Int(steps(pass, $0.baseAddress!)) }
            if made.isEmpty {
                flush()
                runInC(pass)
            } else {
                waiting.append((pass, made))
            }
        }
        flush()
    }

    /// 행을 `band`개씩 묶어 여러 코어에서 나눠 돌린다.
    static func parallel(rows: Int, band: Int, _ body: (Int32, Int32) -> Void) {
        guard rows > 0 else { return }
        DispatchQueue.concurrentPerform(iterations: (rows + band - 1) / band) { index in
            body(Int32(index * band), Int32(min(rows, (index + 1) * band)))
        }
    }
}
