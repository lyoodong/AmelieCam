import CoreImage
import ImageIO

/// 카메라 이미지를 엔진용 픽셀로 바꾸고 결과를 인코딩한다.
/// Core Image는 디코딩·축소·인코딩에만 쓰고 룩은 FilmEngine이 계산한다.
final class FilmGradeProcessor: @unchecked Sendable {
    struct Preview {
        let image: CGImage
        /// 크롭 전 이미지에서 화면에 보이는 영역(0~1, 좌상단 원점).
        let visibleCrop: CGRect
        /// 요청한 프레임에서만 뽑는다.
        let backdrop: BackdropColors?
    }

    private static let previewLongEdge: CGFloat = 1080
    private let lock = NSLock()
    private var engines: [String: FilmEngine] = [:]
    private let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false
    ])

    /// 버전과 룩에 맞는 엔진. 처음 쓸 때 LUT를 읽어 만들고 계속 재사용한다.
    private func engine(for shot: ShotSettings) -> FilmEngine {
        let lut = shot.version.lutName(for: shot.look)
        let key = "\(lut) \(shot.version.id)"
        lock.lock()
        defer { lock.unlock() }
        if let engine = engines[key] { return engine }
        // 앱에 포함된 필수 자원이므로 없으면 빌드 구성 오류다.
        guard let url = Bundle.main.url(forResource: lut, withExtension: "cube"),
              let cube = try? Data(contentsOf: url), let engine = FilmEngine(cube: cube, version: shot.version) else {
            fatalError("\(lut).cube를 읽을 수 없습니다")
        }
        engines[key] = engine
        return engine
    }

    /// `seed`가 바뀔 때마다 그레인 무늬가 바뀐다.
    func preview(_ image: CIImage, shot: ShotSettings, seed: UInt32, samplesBackdrop: Bool) -> Preview? {
        let scale = min(1, Self.previewLongEdge / max(image.extent.width, image.extent.height))
        let source = pixels(from: image, scale: scale)
        let crop = FilmEngine.crop(width: source.width, height: source.height, ratio: shot.ratio)
        guard let result = engine(for: shot).render(source, crop: crop, seed: seed),
              let graded = result.makeImage(colorSpace: colorSpace) else { return nil }
        let width = CGFloat(source.width), height = CGFloat(source.height)
        let visibleCrop = CGRect(
            x: CGFloat(crop.x) / width, y: CGFloat(crop.y) / height,
            width: CGFloat(crop.width) / width, height: CGFloat(crop.height) / height)
        return Preview(image: graded, visibleCrop: visibleCrop,
                       backdrop: samplesBackdrop ? BackdropColors(sampling: result) : nil)
    }

    /// 룩을 적용하고 크롭해 HEIF로 인코딩한다. 촬영 메타데이터는 유지한다.
    func encodePhoto(_ photoData: Data, metadata: [String: Any], shot: ShotSettings) -> (data: Data, thumbnail: CGImage?)? {
        guard let input = CIImage(data: photoData, options: [.applyOrientationProperty: true]) else { return nil }
        let source = pixels(from: input, scale: 1)
        let crop = FilmEngine.crop(width: source.width, height: source.height, ratio: shot.ratio)
        guard let graded = engine(for: shot).render(source, crop: crop, seed: FG_PHOTO_SEED)?
            .makeImage(colorSpace: colorSpace) else {
            return nil
        }

        var properties = metadata
        // 픽셀을 이미 바로 세웠으므로 방향 태그를 초기화한다.
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        properties[kCGImagePropertyMakerAppleDictionary as String] = nil

        let result = CIImage(cgImage: graded).settingProperties(properties)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let representation = context.heifRepresentation(of: result, format: .RGBA8, colorSpace: colorSpace, options: [quality: 0.92])
            ?? context.jpegRepresentation(of: result, colorSpace: colorSpace, options: [quality: 0.92])
        guard let encoded = representation else { return nil }

        let factor = 240 / max(result.extent.width, result.extent.height)
        let small = result.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        return (encoded, context.createCGImage(small, from: small.extent.integral))
    }

    private func pixels(from image: CIImage, scale: CGFloat) -> Pixels {
        let extent = image.extent
        var result = Pixels(width: max(1, Int((extent.width * scale).rounded())),
                            height: max(1, Int((extent.height * scale).rounded())))
        let bounds = CGRect(x: 0, y: 0, width: result.width, height: result.height)
        var prepared = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        if scale != 1 {
            prepared = prepared.clampedToExtent().transformed(by: CGAffineTransform(
                scaleX: bounds.width / extent.width, y: bounds.height / extent.height))
        }
        let rowBytes = result.width * 4
        result.data.withUnsafeMutableBytes { raw in
            context.render(prepared, toBitmap: raw.baseAddress!, rowBytes: rowBytes, bounds: bounds,
                           format: .RGBA8, colorSpace: colorSpace)
        }
        return result
    }
}
