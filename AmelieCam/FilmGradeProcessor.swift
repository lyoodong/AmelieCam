import CoreImage
import ImageIO

/// 프리뷰는 카메라 그대로 보여 주고, 촬영한 사진에만 룩을 입혀 인코딩한다.
/// Core Image는 디코딩·축소·인코딩에만 쓰고 룩은 FilmEngine이 계산한다.
final class FilmGradeProcessor: @unchecked Sendable {
    struct Preview {
        let image: CGImage
        /// 크롭 전 이미지에서 화면에 보이는 영역(0~1, 좌상단 원점).
        let visibleCrop: CGRect
        /// 요청한 프레임에서만 뽑는다.
        let backdrop: BackdropColors?
    }

    private static let previewLongEdge: CGFloat = 1440
    /// `Film.luts`와 같은 순서.
    private let engines = Film.luts.map { name -> FilmEngine in
        // 앱에 포함된 필수 자원이므로 없으면 빌드 구성 오류다.
        guard let url = Bundle.main.url(forResource: name, withExtension: "cube"),
              let cube = try? Data(contentsOf: url), let engine = FilmEngine(cube: cube) else {
            fatalError("\(name).cube를 읽을 수 없습니다")
        }
        return engine
    }
    private let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false
    ])

    /// 필터 없이 카메라 화면 그대로, 저장 사진과 같은 구도로 잘라 보여 준다.
    func preview(_ image: CIImage, ratio: FrameRatio, samplesBackdrop: Bool) -> Preview? {
        let extent = image.extent
        let crop = FilmEngine.crop(width: Int(extent.width), height: Int(extent.height), ratio: ratio)
        let visible = CGRect(x: CGFloat(crop.x), y: CGFloat(crop.y),
                             width: CGFloat(crop.width), height: CGFloat(crop.height))
        // Core Image는 원점이 좌하단이다.
        let area = CGRect(x: extent.minX + visible.minX, y: extent.maxY - visible.maxY,
                          width: visible.width, height: visible.height)
        let shown = pixels(from: image.cropped(to: area),
                           scale: min(1, Self.previewLongEdge / max(area.width, area.height)))
        guard let result = shown.makeImage(colorSpace: colorSpace) else { return nil }
        let visibleCrop = CGRect(x: visible.minX / extent.width, y: visible.minY / extent.height,
                                 width: visible.width / extent.width, height: visible.height / extent.height)
        return Preview(image: result, visibleCrop: visibleCrop,
                       backdrop: samplesBackdrop ? BackdropColors(sampling: shown) : nil)
    }

    /// 룩을 적용하고 크롭한 뒤 검은 프레임을 둘러 HEIF로 인코딩한다. 촬영 메타데이터는 유지한다.
    func encodePhoto(_ photoData: Data, metadata: [String: Any], shot: ShotSettings) -> Data? {
        guard let input = CIImage(data: photoData, options: [.applyOrientationProperty: true]) else { return nil }
        let source = pixels(from: input, scale: 1)
        let crop = FilmEngine.crop(width: source.width, height: source.height, ratio: shot.ratio)
        guard let graded = engines[shot.version].render(source, crop: crop, seed: FG_PHOTO_SEED),
              let framed = FilmEngine.framed(graded).makeImage(colorSpace: colorSpace) else {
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

        let result = CIImage(cgImage: framed).settingProperties(properties)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return context.heifRepresentation(of: result, format: .RGBA8, colorSpace: colorSpace, options: [quality: 0.92])
            ?? context.jpegRepresentation(of: result, colorSpace: colorSpace, options: [quality: 0.92])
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
