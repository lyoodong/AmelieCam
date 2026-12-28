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

    func makeImage(colorSpace: CGColorSpace, alpha: CGImageAlphaInfo = .noneSkipLast) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// film_engine.c 래퍼. 룩 계산은 모두 C 엔진에 있고 여기서는 행 단위 병렬 실행만 맡는다.
final class FilmEngine: @unchecked Sendable {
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

    /// 검은 프레임을 두른 사진. 크기가 띠와 선만큼 커진다.
    static func framed(_ photo: Pixels) -> Pixels {
        let width = Int32(photo.width), height = Int32(photo.height)
        var fullWidth: Int32 = 0, fullHeight: Int32 = 0
        _ = fg_frame_place(width, height, &fullWidth, &fullHeight)
        var result = Pixels(width: Int(fullWidth), height: Int(fullHeight))
        photo.data.withUnsafeBytes { input in
            result.data.withUnsafeMutableBytes { output in
                fg_frame_draw(input.bindMemory(to: UInt8.self).baseAddress, width, height,
                              output.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return result
    }

    func render(_ source: Pixels, crop: fg_rect, seed: UInt32) -> Pixels? {
        var result = Pixels(width: Int(crop.width), height: Int(crop.height))
        let succeeded = source.data.withUnsafeBytes { input in
            result.data.withUnsafeMutableBytes { output -> Bool in
                guard let job = fg_job_create(handle, input.bindMemory(to: UInt8.self).baseAddress,
                                              Int32(source.width), Int32(source.height), crop,
                                              output.bindMemory(to: UInt8.self).baseAddress, seed) else { return false }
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
