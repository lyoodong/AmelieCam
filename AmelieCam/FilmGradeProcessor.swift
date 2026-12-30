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
        let backdrop: BackdropColor?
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
    private let neutralEngine = FilmEngine(cube: FilmEngine.neutralCube)!
    private let lensBlur = LensBlur()
    private let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false
    ])

    /// 거리 모델이 준비되거나 기다릴 시간이 지나면 메인 큐에서 한 번 부른다. 준비됐으면 true.
    func whenPrepared(_ action: @escaping @MainActor @Sendable (Bool) -> Void) { lensBlur.whenPrepared(action) }

    /// 필터 없이 카메라 화면 그대로, 저장 사진과 같은 구도로 잘라 보여 준다.
    func preview(_ image: CIImage, field: CGFloat, ratio: FrameRatio, samplesBackdrop: Bool) -> Preview? {
        let extent = image.extent, view = Self.center(of: extent, field: field)
        let crop = FilmEngine.crop(width: Int(view.width), height: Int(view.height), ratio: ratio)
        // 화면이 35mm 화각의 한가운데를 보여 주므로 위아래가 대칭이다.
        let visible = CGRect(x: view.minX - extent.minX + CGFloat(crop.x), y: view.minY - extent.minY + CGFloat(crop.y),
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
                       backdrop: samplesBackdrop ? BackdropColor(sampling: shown) : nil)
    }

    /// 35mm 화각으로 자르고, 초점 밖을 흐리고, 룩을 입힌 뒤 HEIF로 인코딩한다. 촬영 메타데이터는 유지한다.
    func encodePhoto(_ photoData: Data, isRAW: Bool, metadata: [String: Any], info: CaptureInfo) -> Data? {
        let shot = info.shot
        DevelopStep.enter("RAW 현상")
        guard let input = isRAW ? Self.developRAW(photoData)
                : CIImage(data: photoData, options: [.applyOrientationProperty: true]) else { return nil }
        var source = pixels(from: input.cropped(to: Self.center(of: input.extent, field: info.field)), scale: 1)
        var isBlurred = false
        if shot.blursBackground, let blurred = lensBlur.apply(to: source, focus: Self.focus(of: info), diopters: info.diopters,
                                                               turns: info.uprightTurns, colorSpace: colorSpace) {
            source = blurred
            isBlurred = true
        }
        DevelopStep.enter("필터 적용")
        let crop = FilmEngine.crop(width: source.width, height: source.height, ratio: shot.ratio)
        let engine = shot.usesLUT ? engines[shot.version] : neutralEngine
        guard let graded = engine.render(source, crop: crop, seed: FG_PHOTO_SEED,
                                         soften: Float(shot.softness) / 10, grain: Float(shot.grain) / 100)?
            .makeImage(colorSpace: colorSpace) else { return nil }

        var properties = metadata
        // 픽셀을 이미 바로 세웠으므로 방향 태그를 초기화한다.
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            if info.field < 1 { exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] = 35 } // 잘라서 맞춘 화각
            // 임시: 찍은 사진을 보고 값을 정하려고 렌즈 위치와 그때의 설정을 남긴다.
            // model은 거리 모델을 준비하는 데 걸린 시간(초)이고 아직 끝나지 않았으면 -1, cpu는 GPU 대신 CPU로 돌렸는지다.
            // lut는 필터 버전이고 껐으면 0이다.
            let model = lensBlur.status
            let seconds = model?.seconds ?? -1, usesCPU = model?.isCPU ?? false
            let lut = shot.usesLUT ? shot.version + 1 : 0
            exif[kCGImagePropertyExifUserComment as String] = String(
                format: "lens %.3f blur %d raw %d soften %.1f grain %.2f model %.1f cpu %d lut %d", info.lensPosition,
                isBlurred ? 1 : 0, isRAW ? 1 : 0, Double(shot.softness) / 10, Double(shot.grain) / 100,
                seconds, usesCPU ? 1 : 0, lut)
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        properties[kCGImagePropertyMakerAppleDictionary as String] = nil
        properties[kCGImagePropertyDNGDictionary as String] = nil

        DevelopStep.enter("사진 파일 만들기")
        let result = CIImage(cgImage: graded).settingProperties(properties)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return context.heifRepresentation(of: result, format: .RGBA8, colorSpace: colorSpace, options: [quality: 0.92])
            ?? context.jpegRepresentation(of: result, colorSpace: colorSpace, options: [quality: 0.92])
    }

    /// 아이폰이 윤곽을 세우고 잔무늬를 뭉개기 전의 RAW를 현상한다.
    private static func developRAW(_ data: Data) -> CIImage? {
        guard let raw = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else { return nil }
        if raw.isSharpnessSupported { raw.sharpnessAmount = 0 }
        if raw.isDetailSupported { raw.detailAmount = 0 }
        if raw.isContrastSupported { raw.contrastAmount = 0 }
        // 색 얼룩은 기본값대로 지우고, 밝기 노이즈는 입자처럼 보이므로 절반만 지운다.
        if raw.isLuminanceNoiseReductionSupported { raw.luminanceNoiseReductionAmount *= 0.5 }
        return raw.outputImage
    }

    /// 가운데에서 폭과 높이의 `field`만큼 차지하는 정수 영역.
    private static func center(of extent: CGRect, field: CGFloat) -> CGRect {
        let x = (extent.width * (1 - field) / 2).rounded(), y = (extent.height * (1 - field) / 2).rounded()
        return extent.insetBy(dx: x, dy: y)
    }

    /// 눌러서 초점을 맞춘 곳을, 바로 세우고 35mm 화각으로 자른 사진의 좌표로 바꾼다.
    private static func focus(of info: CaptureInfo) -> CGPoint? {
        guard let point = info.shot.focus else { return nil }
        let turned = info.angle == 180 ? CGPoint(x: 1 - point.x, y: 1 - point.y) : point
        return CGPoint(x: (turned.x - 0.5) / info.field + 0.5, y: (turned.y - 0.5) / info.field + 0.5)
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
