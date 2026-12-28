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

    /// 필름 액자를 두른 사진. 크기가 띠와 옆선만큼 커진다.
    static func framed(_ photo: Pixels) -> Pixels {
        photo.data.withUnsafeBytes { input in
            drawFrame(around: input.bindMemory(to: UInt8.self).baseAddress, width: photo.width, height: photo.height)
        }
    }

    /// 사진 자리를 비운 투명한 액자. 촬영 화면에 얹는다.
    static func emptyFrame(width: Int, height: Int) -> Pixels {
        drawFrame(around: nil, width: width, height: height)
    }

    private static func drawFrame(around photo: UnsafePointer<UInt8>?, width: Int, height: Int) -> Pixels {
        var fullWidth: Int32 = 0, fullHeight: Int32 = 0
        _ = fg_frame_place(Int32(width), Int32(height), &fullWidth, &fullHeight)
        var result = Pixels(width: Int(fullWidth), height: Int(fullHeight))
        result.data.withUnsafeMutableBytes { output in
            fg_frame_draw(photo, Int32(width), Int32(height), Film.edge.print, Film.edge.notches,
                          output.bindMemory(to: UInt8.self).baseAddress)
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
