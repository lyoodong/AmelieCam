import CoreImage
import ImageIO

/// 촬영 화면에 리코 GR의 색과 고른 룩을 입혀 보여 주고, 촬영한 RAW를 같은 색으로 현상해 인코딩한다.
/// Core Image는 RAW 풀기·축소·인코딩에만 쓰고 색과 HDF는 GREngine이, 촬영 화면의 색은 ViewTone이 계산한다.
final class PhotoDeveloper: @unchecked Sendable {
    struct Preview {
        let image: CGImage
        /// 크롭 전 이미지에서 화면에 보이는 영역(0~1, 좌상단 원점).
        let visibleCrop: CGRect
        /// 요청한 프레임에서만 뽑는다.
        let backdrop: BackdropColor?
    }

    private static let previewLongEdge: CGFloat = 1440
    /// RAW 사진의 하이라이트를 눌러 밝은 하늘이 날아가지 않게 하는 정도.
    private static let highlight: Float = 0.3

    private let lensBlur = LensBlur()
    private let viewTone = ViewTone()
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false
    ])

    /// 거리 모델을 뉴럴 엔진에 맞게 바꾸는 동안 스플래시를 띄워야 하면 true.
    var needsSplash: Bool { lensBlur.needsSplash }

    /// 그 일이 끝나거나 기다릴 시간이 지나면 메인 큐에서 한 번 부른다.
    func whenSettled(_ action: @escaping @MainActor @Sendable () -> Void) { lensBlur.whenSettled(action) }

    /// 지금 촬영 화면의 빛의 양.
    var viewLight: gr_levels? { viewTone.light }

    /// 촬영 화면에 입힐 필름과 인화지 효과를 바꾼다.
    func showLook(of shot: ShotSettings) { viewTone.show(Look(shot)) }

    /// 저장 사진과 같은 구도로 자르고 색을 입힌다. HDF와 입자, 배경 흐림은 찍은 뒤에만 입힌다. `equivalent`는 카메라 화면 전체의 환산 화각(mm).
    func preview(_ image: CIImage, equivalent: CGFloat, focal: FocalLength, samplesBackdrop: Bool) -> Preview? {
        let area = Frame.area(in: image.extent, equivalent: equivalent, focal: focal)
        let scale = min(1, Self.previewLongEdge / max(area.width, area.height))
        var shown = Pixels(width: max(1, Int((area.width * scale).rounded())), height: max(1, Int((area.height * scale).rounded())))
        render(image.cropped(to: area), width: shown.width, height: shown.height, into: &shown.data,
               pixelBytes: 4, format: .RGBA8, colorSpace: Pixels.colorSpace)
        if samplesBackdrop { viewTone.measure(shown) }
        viewTone.apply(to: &shown)
        guard let result = shown.makeImage() else { return nil }
        return Preview(image: result, visibleCrop: Frame.share(of: area, in: image.extent),
                       backdrop: samplesBackdrop ? BackdropColor(sampling: shown) : nil)
    }

    /// 화각대로 자르고, 초점 밖을 흐리고, 리코의 색과 HDF, 입자, 룩을 입힌 뒤 HEIF로 인코딩한다. 촬영 메타데이터는 유지한다.
    func encodePhoto(_ photoData: Data, isRAW: Bool, metadata: [String: Any], info: CaptureInfo) -> Data? {
        DevelopStep.enter(.raw)
        let startedAt = ProcessInfo.processInfo.systemUptime
        let shot = info.shot
        guard let input = isRAW ? LinearPhoto(raw: photoData) : LinearPhoto(processed: photoData) else { return nil }
        let extent = input.image.extent, area = Frame.area(in: extent, equivalent: info.equivalent, focal: shot.focal)
        // GR처럼 든 방향대로 세워서 저장한다. 셀카는 촬영 화면에서 본 대로 좌우를 뒤집는다.
        let turned = input.image.cropped(to: area).oriented(Frame.orientation(turns: info.uprightTurns))
        let upright = shot.isSelfie ? turned.oriented(.upMirrored) : turned
        var source = LinearPixels(width: Int(upright.extent.width.rounded()), height: Int(upright.extent.height.rounded()))
        render(upright, width: source.width, height: source.height, into: &source.data,
               pixelBytes: 8, format: .RGBAh, colorSpace: LinearPixels.colorSpace)
        // RAW는 GR 기준 노출로 현상하고 밝은 하늘은 눌러 담는다. 보통 사진은 화면과 같은 처리를 거쳤으므로 밝기를 바꾸지 않는다.
        let levels = source.levels, seen = shot.viewLight ?? gr_levels(middle: 0, high: 0)
        let exposure = gr_exposure(gain: input.usual, shoulder: isRAW ? Self.highlight : 0)

        var focus = LensBlur.Focus(points: [Self.focus(of: info, area: Frame.share(of: area, in: extent))], diopters: info.diopters)
        var isBlurred = false, usesGPU = false
        if let blurred = lensBlur.apply(to: source, gain: input.gain, focus: focus, strength: shot.focal.blur,
                                        selfie: shot.isSelfie ? (shot.focal, info.focusSource != .auto) : nil) {
            source = blurred.pixels
            focus = blurred.focus
            isBlurred = true
            usesGPU = blurred.usesGPU
        }
        DevelopStep.enter(.look)
        guard let developed = GREngine.develop(source, exposure: exposure, hdf: shot.usesHDF ? 1 : 0,
                                                grain: Float(shot.grain) / 10, look: Look(shot))?.makeImage() else { return nil }

        DevelopStep.enter(.encode)
        var properties = metadata
        // 픽셀을 이미 바로 세웠으므로 방향 태그를 초기화한다.
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] = shot.focal.rawValue // 잘라서 맞춘 화각
            // 임시: 찍은 사진을 보고 값을 정하려고 그때의 설정과 센서 값, 단계마다 걸린 시간을 남긴다.
            // base는 RAW의 기준 노출(EV), mid와 high는 곱하기 전 빛의 양의 중간값과 상위 1%다.
            // view는 셔터를 누를 때 촬영 화면의 빛의 양의 중간값과 상위 1%, bend는 밝은 곳을 누른 정도다. 화면 추종은 쓰지 않고 참고용으로만 남긴다.
            // look은 필름과 버전이고 끄면 none, print는 인화지 효과다.
            // focus는 선명하게 남긴 곳(사진 안의 0~1 좌표), tap은 0이면 자동, 1이면 누른 물체를 놓침, 2면 따라감, 3이면 길게 눌러 고정함이다.
            // selfie는 앞면 카메라인지, dist는 초점까지의 거리로 어림한 값(m), points는 초점의 수다. 셀카에서 얼굴이 여럿이면 2 이상이다.
            // near와 far는 아이폰이 기록한 초점 거리의 범위(m), tof는 LiDAR로 잰 거리와 그 확신이다. 애플이 문서로 약속한 값은 아니고, 없으면 -1이다.
            // af는 초점이 잡힐 때까지 기다린 시간(초)이고, 1이 넘으면 잡지 못하고 찍은 것이다. smudge는 렌즈 얼룩이다.
            // model은 첫 거리 모델을 준비하는 데 걸린 시간(초)이고 아직 끝나지 않았으면 -1, unit은 0이면 GPU, 1이면 CPU, 2면 뉴럴 엔진이다.
            // shot은 셔터를 누르고 아이폰이 사진을 넘겨줄 때까지, ready는 현상을 시작할 때까지 걸린 시간(초)이다. 그 뒤는 단계마다 걸린 시간이고, before 뒤는 바로 앞 사진의 것이다.
            // gpu는 배경 흐림을 GPU로 계산했으면 1, C로 계산했으면 0이다.
            // neural은 뉴럴 엔진을 준비한 시간(초), 시험 그림을 뉴럴 엔진과 첫 모델로 계산한 시간(초), 두 결과가 다른 정도다. 준비 시간이 음수면 LensBlur.NeuralReport를 본다.
            let model = lensBlur.status
            let look = shot.film.map { "\($0.rawValue)\(shot.version(of: $0) + 1)" } ?? "none"
            exif[kCGImagePropertyExifUserComment as String] = String(
                format: "lens %.3f raw %d hdf %d blur %d grain %.1f base %.2f gain %.2f bend %.2f mid %.3f high %.3f view %.3f %.3f model %.1f unit %d neural %.1f %.2f %.2f %.3f gpu %d ",
                info.lensPosition, isRAW ? 1 : 0, shot.usesHDF ? 1 : 0, isBlurred ? Int((shot.focal.blur * 100).rounded()) : 0, Double(shot.grain) / 10,
                input.baseline, exposure.gain, exposure.shoulder, levels.middle, levels.high, seen.middle, seen.high, model.seconds, model.unit?.rawValue ?? -1,
                model.neural.seconds, model.neural.pace, model.neural.firstPace, model.neural.difference, usesGPU ? 1 : 0)
                + "look \(look) print \(shot.usesPrint ? 1 : 0) "
                + String(format: "focus %.2f %.2f tap %d af %.2f smudge %d selfie %d dist %.2f points %d ",
                         focus.points[0].x, focus.points[0].y, info.focusSource.rawValue, info.focusWait, info.smudge,
                         shot.isSelfie ? 1 : 0, 1 / max(focus.diopters, 0.01), focus.points.count)
                + Self.appleFocus(in: metadata) + String(format: "shot %.2f ready %.2f ", info.captureTime, startedAt - info.pressedAt)
                + DevelopStep.timings
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        properties[kCGImagePropertyMakerAppleDictionary as String] = nil
        properties[kCGImagePropertyDNGDictionary as String] = nil

        let result = CIImage(cgImage: developed).settingProperties(properties)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return context.heifRepresentation(of: result, format: .RGBA8, colorSpace: Pixels.colorSpace, options: [quality: 0.94])
            ?? context.jpegRepresentation(of: result, colorSpace: Pixels.colorSpace, options: [quality: 0.94])
    }

    /// 임시: 앱이 어림한 거리와 견주려고 아이폰이 기록한 초점 거리를 읽는다.
    private static func appleFocus(in metadata: [String: Any]) -> String {
        let notes = metadata[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] ?? [:]
        let range = (notes["12"] as? [NSNumber] ?? []).map(\.doubleValue).sorted()
        let depth = (notes["56"] as? NSNumber)?.intValue ?? -1, confidence = (notes["61"] as? NSNumber)?.intValue ?? -1
        return String(format: "near %.2f far %.2f tof %d %d ", range.first ?? -1, range.last ?? -1, depth, confidence)
    }

    /// 렌즈가 초점을 맞춘 곳을, 잘라서 세운 사진의 좌표로 바꾼다. 셀카는 사진처럼 좌우를 뒤집는다.
    private static func focus(of info: CaptureInfo, area: CGRect) -> CGPoint {
        let point = info.focus
        let turned = info.angle == 180 ? CGPoint(x: 1 - point.x, y: 1 - point.y) : point
        var result = CGPoint(x: (turned.x - area.minX) / area.width, y: (turned.y - area.minY) / area.height)
        for _ in 0..<info.uprightTurns { result = CGPoint(x: 1 - result.y, y: result.x) }
        if info.shot.isSelfie { result.x = 1 - result.x }
        return result
    }

    private func render(_ image: CIImage, width: Int, height: Int, into data: inout Data, pixelBytes: Int,
                        format: CIFormat, colorSpace: CGColorSpace) {
        let extent = image.extent, bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var prepared = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        if extent.size != bounds.size {
            prepared = prepared.clampedToExtent().transformed(by: CGAffineTransform(
                scaleX: bounds.width / extent.width, y: bounds.height / extent.height))
        }
        data.withUnsafeMutableBytes { raw in
            context.render(prepared, toBitmap: raw.baseAddress!, rowBytes: width * pixelBytes, bounds: bounds,
                           format: format, colorSpace: colorSpace)
        }
    }
}
