import CoreGraphics
import Foundation

/// 줄 사이 여백이 없는 RGBA8(Display P3) 픽셀.
struct Pixels {
    let width: Int
    let height: Int
    var data: Data

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        data = Data(count: width * height * 4)
    }

    /// 시계 방향으로 90도씩 `quarters`번 돌린 사진.
    func turned(_ quarters: Int) -> Pixels {
        guard quarters % 4 != 0 else { return self }
        let swaps = quarters % 2 != 0
        var result = Pixels(width: swaps ? height : width, height: swaps ? width : height)
        data.withUnsafeBytes { input in
            result.data.withUnsafeMutableBytes { output in
                lb_turn(input.bindMemory(to: UInt8.self).baseAddress, Int32(width), Int32(height), Int32(quarters),
                        output.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return result
    }

    func makeImage(colorSpace: CGColorSpace) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// film_engine.c 래퍼. 룩 계산은 모두 C 엔진에 있고 여기서는 행 단위 병렬 실행만 맡는다.
final class FilmEngine: @unchecked Sendable {
    /// 색을 바꾸지 않는 LUT. LUT만 끄고 비교할 때 쓴다.
    static let neutralCube = Data("""
        LUT_3D_SIZE 2
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """.utf8)

    private let handle: OpaquePointer

    init?(cube: Data) {
        let created = cube.withUnsafeBytes { raw in
            fg_create(raw.bindMemory(to: CChar.self).baseAddress, raw.count, fg_latest_version())
        }
        guard let engine = created else { return nil }
        handle = engine
    }

    deinit { fg_destroy(handle) }

    static func crop(width: Int, height: Int, ratio: FrameRatio) -> fg_rect {
        fg_crop_ratio(Int32(width), Int32(height), ratio.longSide, ratio.shortSide)
    }

    func render(_ source: Pixels, crop: fg_rect, seed: UInt32, soften: Float, grain: Float) -> Pixels? {
        var result = Pixels(width: Int(crop.width), height: Int(crop.height))
        let succeeded = source.data.withUnsafeBytes { input in
            result.data.withUnsafeMutableBytes { output -> Bool in
                guard let job = fg_job_create(handle, input.bindMemory(to: UInt8.self).baseAddress,
                                              Int32(source.width), Int32(source.height), crop,
                                              output.bindMemory(to: UInt8.self).baseAddress, seed, soften, grain) else { return false }
                defer { fg_job_destroy(job) }
                let band = 32
                for pass in 0..<fg_pass_count() {
                    let rows = Int(fg_pass_rows(job, pass))
                    DispatchQueue.concurrentPerform(iterations: (rows + band - 1) / band) { index in
                        fg_run(job, pass, Int32(index * band), Int32(min(rows, (index + 1) * band)))
                    }
                }
                return true
            }
        }
        return succeeded ? result : nil
    }
}
