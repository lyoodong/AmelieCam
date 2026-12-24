import CoreImage
import ImageIO

/// 카메라 이미지를 엔진용 픽셀로 바꾸고 결과를 인코딩한다.
/// Core Image는 디코딩·축소·인코딩에만 쓰고 룩은 FilmEngine이 계산한다.
final class FilmGradeProcessor: @unchecked Sendable {
    struct Preview {
        let image: CGImage
        /// 크롭 전 이미지에서 화면에 보이는 영역(0~1, 좌상단 원점).
        let visibleCrop: CGRect
    }

    private static let previewLongEdge: CGFloat = 1080
    private let engines: [Look: FilmEngine]
    private let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false
    ])

    /// 모든 룩의 엔진이 들어 있어야 한다.
    init(engines: [Look: FilmEngine]) {
        self.engines = engines
    }

    /// `seed`를 프레임마다 바꾸면 그레인이 움직인다.
    func preview(_ image: CIImage, shot: ShotSettings, sideways: Bool, seed: UInt32) -> Preview? {
        let scale = min(1, Self.previewLongEdge / max(image.extent.width, image.extent.height))
        let source = pixels(from: image, scale: scale)
        let crop = FilmEngine.crop(width: source.width, height: source.height, framing: shot.framing, sideways: sideways)
        guard let result = engines[shot.look]?.render(source, crop: crop, seed: seed)?.makeImage(colorSpace: colorSpace) else {
            return nil
        }
        let width = CGFloat(source.width), height = CGFloat(source.height)
        return Preview(image: result, visibleCrop: CGRect(
            x: CGFloat(crop.x) / width, y: CGFloat(crop.y) / height,
            width: CGFloat(crop.width) / width, height: CGFloat(crop.height) / height))
    }

    /// 룩을 적용하고 크롭해 HEIF로 인코딩한다. 촬영 메타데이터는 유지한다.
    func encodePhoto(_ photoData: Data, metadata: [String: Any], shot: ShotSettings) -> (data: Data, thumbnail: CGImage?)? {
        guard let input = CIImage(data: photoData, options: [.applyOrientationProperty: true]) else { return nil }
        let source = pixels(from: input, scale: 1)
        let crop = FilmEngine.crop(width: source.width, height: source.height, framing: shot.framing, sideways: false)
        guard let graded = engines[shot.look]?.render(source, crop: crop, seed: FG_PHOTO_SEED)?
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
