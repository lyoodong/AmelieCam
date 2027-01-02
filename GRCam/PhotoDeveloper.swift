import CoreImage
import CoreVideo
import ImageIO

/// 카메라가 넘겨준 사진.
struct ShotPhoto {
    /// RAW 화소. 보통 사진이면 nil.
    var pixels: CVPixelBuffer?
    var isRAW: Bool
    var metadata: [String: Any]
    /// 파일로 바꾼 사진. RAW는 DNG로 압축하느라 시간이 걸려서 필요할 때만 만든다.
    var makeFile: () -> Data?
}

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

    /// RAW 화소를 바로 푼 것과 DNG를 푼 것이 다른 정도. 이름 뒤에 카메라의 앞뒤를 붙인다.
    private static let directKey = "rawDifference"
    /// 이보다 다르면 전처럼 DNG를 거친다. 맥에서 같은 RAW로 재 보니 0이었고, 노이즈를 지우는 정도만 달라도 0.006이었다.
    private static let directTolerance = 0.001
    private static let missingKey = "rawMissing"
    /// 열리지 않거나, 크기나 기준 노출부터 달라 견줄 수 없을 때의 값.
    private static let mismatch = 9.0

    private let viewTone = ViewTone()
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .cacheIntermediates: false
    ])

    /// 지금 촬영 화면의 빛의 양.
    var viewLight: gr_levels? { viewTone.light }

    /// 촬영 화면에 입힐 필름과 인화지 효과를 바꾼다.
    func showLook(of shot: ShotSettings) { viewTone.show(Look(shot)) }

    /// 저장 사진과 같은 구도로 자르고 색을 입힌다. HDF와 입자는 찍은 뒤에만 입힌다. `equivalent`는 카메라 화면 전체의 환산 화각(mm).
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

    /// 촬영 화면에 보인 만큼만 잘라 리코의 색과 HDF, 입자, 룩을 입힌다. 파일에 남길 촬영 메타데이터도 함께 돌려준다.
    func develop(_ photo: ShotPhoto, info: CaptureInfo) -> (image: CGImage, properties: [String: Any])? {
        DevelopStep.enter(.raw)
        let startedAt = ProcessInfo.processInfo.systemUptime
        let shot = info.shot, isRAW = photo.isRAW, metadata = photo.metadata
        let apart = BuildMemory.value(Self.directKey(shot)) ?? -1.0
        let direct = isRAW && (0..<Self.directTolerance).contains(apart) ? photo.pixels.flatMap { LinearPhoto(pixels: $0, metadata: metadata) } : nil
        guard let input = direct ?? photo.makeFile().flatMap({ isRAW ? LinearPhoto(raw: $0) : LinearPhoto(processed: $0) }) else { return nil }
        let extent = input.image.extent, area = Frame.area(in: extent, equivalent: info.equivalent, focal: shot.focal)
        // GR처럼 든 방향대로 세워서 저장한다. 셀카는 촬영 화면에서 본 대로 좌우를 뒤집는다.
        let turned = input.image.cropped(to: area).oriented(Frame.orientation(turns: info.uprightTurns))
        let upright = shot.isSelfie ? turned.oriented(.upMirrored) : turned
        var source = LinearPixels(width: Int(upright.extent.width.rounded()), height: Int(upright.extent.height.rounded()))
        render(upright, width: source.width, height: source.height, into: &source.data,
               pixelBytes: 8, format: .RGBAh, colorSpace: LinearPixels.colorSpace)
        // RAW는 GR 기준 노출로 현상하고 밝은 하늘은 눌러 담는다. 보통 사진은 화면과 같은 처리를 거쳤으므로 밝기를 바꾸지 않는다.
        let levels = source.levels, seen = shot.viewLight ?? gr_levels(middle: 0, high: 0)
        let exposure = gr_exposure(gain: input.gain, shoulder: isRAW ? Self.highlight : 0)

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
            // tap은 초점을 정한 방법으로 0이면 자동, 1이면 누른 물체를 놓침, 2면 따라감, 3이면 길게 눌러 고정함이다. selfie는 앞면 카메라인지다.
            // af는 초점이 잡힐 때까지 기다린 시간(초)이고, 1이 넘으면 잡지 못하고 찍은 것이다. smudge는 렌즈 얼룩이다.
            // shot은 셔터를 누르고 아이폰이 사진을 넘겨줄 때까지, ready는 현상을 시작할 때까지 걸린 시간(초)이다. 그 뒤는 단계마다 걸린 시간이고, before 뒤는 바로 앞 사진의 것이다.
            // call은 셔터를 누르고 카메라에 사진을 맡길 때까지, open과 close는 센서가 빛을 받기 시작할 때와 마칠 때까지 걸린 시간(초)이다.
            // direct는 RAW 화소를 바로 풀었으면 1, DNG를 거쳤으면 0이고, 뒤는 두 가지로 푼 결과가 다른 정도다. 아직 견주지 않았으면 -1이다.
            // missing은 DNG를 거쳤을 때만 남긴다. DNG에는 있지만 아이폰이 사진과 함께 넘겨준 정보에는 없는 항목이다.
            let look = shot.film.map { "\($0.rawValue)\(shot.version(of: $0) + 1)" } ?? "none"
            exif[kCGImagePropertyExifUserComment as String] = String(
                format: "lens %.3f raw %d hdf %d grain %.1f base %.2f gain %.2f bend %.2f mid %.3f high %.3f view %.3f %.3f ",
                info.lensPosition, isRAW ? 1 : 0, shot.usesHDF ? 1 : 0, Double(shot.grain) / 10,
                input.baseline, exposure.gain, exposure.shoulder, levels.middle, levels.high, seen.middle, seen.high)
                + "look \(look) print \(shot.usesPrint ? 1 : 0) "
                + String(format: "tap %d af %.2f smudge %d selfie %d direct %d %.4f ",
                         info.focusSource.rawValue, info.focusWait, info.smudge, shot.isSelfie ? 1 : 0, direct != nil ? 1 : 0, apart)
                + (direct == nil ? "missing \(BuildMemory.value(Self.missingKey) ?? "-") " : "")
                + info.moments + String(format: "shot %.2f ready %.2f ", info.captureTime, startedAt - info.pressedAt)
                + DevelopStep.timings
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        properties[kCGImagePropertyMakerAppleDictionary as String] = nil
        properties[kCGImagePropertyDNGDictionary as String] = nil

        return (developed, properties)
    }

    /// 현상한 사진을 HEIF 파일로 만든다.
    func encode(_ image: CGImage, properties: [String: Any]) -> Data? {
        let result = CIImage(cgImage: image).settingProperties(properties)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return context.heifRepresentation(of: result, format: .RGBA8, colorSpace: Pixels.colorSpace, options: [quality: 0.94])
            ?? context.jpegRepresentation(of: result, colorSpace: Pixels.colorSpace, options: [quality: 0.94])
    }

    /// 첫 사진이 늦지 않게, 작은 빈 RAW를 한 번 현상해 아이폰이 처음에만 하는 준비를 미리 시킨다.
    func warmUp() {
        let width = 1024, height = 768
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_14Bayer_RGGB,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &created)
        guard let blank = created else { return }
        CVPixelBufferLockBaseAddress(blank, [])
        if let base = CVPixelBufferGetBaseAddress(blank) { memset(base, 4, CVPixelBufferGetBytesPerRow(blank) * height) }
        CVPixelBufferUnlockBaseAddress(blank, [])
        let metadata: [String: Any] = [kCGImagePropertyDNGDictionary as String: [
            kCGImagePropertyDNGBlackLevel as String: [528], kCGImagePropertyDNGWhiteLevel as String: [4095],
            kCGImagePropertyDNGAsShotNeutral as String: [0.5, 1, 0.6], kCGImagePropertyDNGCalibrationIlluminant1 as String: 21,
            kCGImagePropertyDNGColorMatrix1 as String: [1, -0.35, -0.1, -0.45, 1.3, 0.15, -0.05, 0.2, 0.55],
            kCGImagePropertyDNGNoiseProfile as String: [0.0001, 0.0000005]
        ]]
        guard let photo = LinearPhoto(pixels: blank, metadata: metadata) else { return }
        var source = LinearPixels(width: width, height: height)
        render(photo.image, width: width, height: height, into: &source.data, pixelBytes: 8, format: .RGBAh, colorSpace: LinearPixels.colorSpace)
        if let image = GREngine.develop(source, exposure: gr_exposure(gain: 1, shoulder: 0), hdf: 1, grain: 0.5, look: nil)?.makeImage() {
            _ = encode(image, properties: [:])
        }
    }

    // MARK: - RAW 화소를 바로 풀기

    private static func directKey(_ shot: ShotSettings) -> String { directKey + (shot.isSelfie ? ".front" : ".back") }

    /// 이 카메라로 처음 찍은 RAW를 두 가지로 풀어 견주고, 결과가 같으면 다음 사진부터 DNG를 거치지 않는다. 사진을 저장한 뒤에 부른다.
    func checkPixels(of photo: ShotPhoto, info: CaptureInfo) {
        let key = Self.directKey(info.shot), known: Double? = BuildMemory.value(key)
        guard known == nil, photo.isRAW, let pixels = photo.pixels, let file = photo.makeFile(), let expected = LinearPhoto(raw: file) else { return }
        BuildMemory.save(Self.missing(in: photo.metadata, from: file), for: Self.missingKey)
        guard let found = LinearPhoto(pixels: pixels, metadata: photo.metadata), found.image.extent == expected.image.extent,
              abs(found.baseline - expected.baseline) < 0.01 else { return BuildMemory.save(Self.mismatch, for: key) }
        let area = Frame.area(in: expected.image.extent, equivalent: info.equivalent, focal: .mm40)
        func draw(_ image: CIImage) -> LinearPixels {
            var pixels = LinearPixels(width: Int(area.width), height: Int(area.height))
            render(image.cropped(to: area), width: pixels.width, height: pixels.height, into: &pixels.data, pixelBytes: 8, format: .RGBAh,
                   colorSpace: LinearPixels.colorSpace)
            return pixels
        }
        BuildMemory.save(min(draw(found.image).difference(from: draw(expected.image)), Self.mismatch), for: key)
    }

    /// 임시: DNG 파일에는 있지만 사진의 정보에는 없는 항목. 두 가지로 푼 결과가 다르면 원인을 찾는 데 쓴다.
    private static func missing(in metadata: [String: Any], from file: Data) -> String {
        guard let source = CGImageSourceCreateWithData(file as CFData, nil),
              let written = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return "" }
        let groups = [kCGImagePropertyDNGDictionary, kCGImagePropertyExifDictionary].map { $0 as String }
        return groups.flatMap { group -> [String] in
            let found = metadata[group] as? [String: Any] ?? [:]
            return (written[group] as? [String: Any] ?? [:]).keys.filter { found[$0] == nil }.sorted()
        }.joined(separator: ",")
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
