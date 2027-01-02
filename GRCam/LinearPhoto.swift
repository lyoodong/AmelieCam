import CoreImage
import ImageIO

/// 톤을 입히기 전, 빛의 양 그대로 펼친 사진.
struct LinearPhoto {
    /// GR의 RAW에 적힌 기준 노출(EV). 밝기 곡선은 이만큼 어둡게 찍힌 센서 값에서 쟀다.
    private static let referenceExposure: Float = -0.506

    /// 화면에서 본 밝기를 모를 때 RAW에 더 곱하는 값. 아이폰은 같은 장면을 GR보다 밝게 찍어서 기준 노출만 맞추면 하늘이 날아간다.
    private static let rawBrightness: Float = 0.6

    /// 촬영 화면이 남기는 채도. gr_engine.c의 VIEW_COLOR와 같은 값이다.
    private static let viewColor: CGFloat = 0.67

    let image: CIImage
    /// RAW에 적힌 기준 노출(EV).
    let baseline: Float
    /// 빛의 양에 곱해 GR과 기준 노출을 맞추는 값. 거리를 추정하는 그림은 이 밝기로 만든다.
    let gain: Float
    /// 화면에서 본 밝기를 모를 때 저장하는 사진에 곱하는 값.
    let usual: Float

    /// DNG 파일을 푼다.
    init?(raw data: Data) { self.init(CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image")) }

    /// 카메라가 넘겨준 RAW 화소를 바로 푼다. DNG로 압축했다가 다시 푸는 시간이 들지 않는다(맥에서 160ms → 40ms).
    init?(pixels: CVPixelBuffer, metadata: [String: Any]) {
        var properties = metadata
        if var dng = metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any] {
            // DNG를 풀 때와 똑같이 읽히게 맞춘다. 검은색의 기준은 네 화소의 값이 모두 있어야 하고, 노이즈는 첫 색의 값 둘만 있어야 한다.
            // 맞추지 않으면 색이 틀어지거나 노이즈를 더 지워 질감이 뭉개진다.
            let black = kCGImagePropertyDNGBlackLevel as String, noise = kCGImagePropertyDNGNoiseProfile as String
            if let levels = dng[black] as? [NSNumber], levels.count == 1 { dng[black] = [NSNumber](repeating: levels[0], count: 4) }
            if let level = dng[black] as? NSNumber { dng[black] = [NSNumber](repeating: level, count: 4) }
            if let profile = dng[noise] as? [NSNumber], profile.count > 2 { dng[noise] = Array(profile.prefix(2)) }
            properties[kCGImagePropertyDNGDictionary as String] = dng
        }
        // 센서의 색 배열이 없으면 열리지 않는다.
        var exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        if exif[kCGImagePropertyExifCFAPattern as String] == nil {
            exif[kCGImagePropertyExifCFAPattern as String] = Self.colors(of: CVPixelBufferGetPixelFormatType(pixels))
            properties[kCGImagePropertyExifDictionary as String] = exif
        }
        let raw = CIRAWFilter(cvPixelBuffer: pixels, properties: properties)
        if let tag = metadata[kCGImagePropertyOrientation as String] as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: tag.uint32Value) { raw?.orientation = orientation }
        self.init(raw)
    }

    /// 센서의 왼쪽 위 네 화소의 색. 0은 빨강, 1은 초록, 2는 파랑이다.
    private static func colors(of format: OSType) -> [Int]? {
        switch format {
        case kCVPixelFormatType_14Bayer_RGGB: [0, 1, 1, 2]
        case kCVPixelFormatType_14Bayer_BGGR: [2, 1, 1, 0]
        case kCVPixelFormatType_14Bayer_GRBG: [1, 0, 2, 1]
        case kCVPixelFormatType_14Bayer_GBRG: [1, 2, 0, 1]
        default: nil
        }
    }

    /// RAW를 톤 보정 없이 편다. 아이폰이 윤곽을 세우고 어두운 곳을 밝히는 처리는 모두 끈다.
    private init?(_ filter: CIRAWFilter?) {
        guard let raw = filter else { return nil }
        baseline = raw.baselineExposure
        raw.baselineExposure = 0
        raw.boostAmount = 0 // 전체 톤 곡선 없음
        raw.shadowBias = 0
        raw.isGamutMappingEnabled = false
        if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }
        if raw.isSharpnessSupported { raw.sharpnessAmount = 0 }
        if raw.isDetailSupported { raw.detailAmount = 0 }
        if raw.isContrastSupported { raw.contrastAmount = 0 }
        // 색 얼룩은 기본값대로 지우고, 밝기 노이즈는 질감까지 뭉개지 않게 절반만 지운다.
        if raw.isLuminanceNoiseReductionSupported { raw.luminanceNoiseReductionAmount *= 0.5 }
        guard let output = raw.outputImage else { return nil }
        image = output
        // 카메라마다 센서를 어둡게 찍는 정도가 달라, 기준 노출의 차이만큼 밝혀 GR과 맞춘다.
        gain = min(max(exp2(baseline - Self.referenceExposure), 0.7), 4)
        usual = gain * Self.rawBrightness
    }

    /// 아이폰이 처리한 보통 사진. 촬영 화면의 영상과 같은 처리를 거쳤으므로, 밝기와 채도를 촬영 화면과 똑같이 맞춰 GR의 곡선에 넣는다.
    init?(processed data: Data) {
        guard let output = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        // 작업 색 공간(선형 P3)의 밝기를 남기고 색만 줄인다.
        let light: [CGFloat] = [0.229, 0.6917, 0.0793], rest = 1 - Self.viewColor
        func row(_ channel: Int) -> CIVector {
            func share(_ i: Int) -> CGFloat { rest * light[i] + (i == channel ? Self.viewColor : 0) }
            return CIVector(x: share(0), y: share(1), z: share(2), w: 0)
        }
        image = output.applyingFilter("CIColorMatrix", parameters: ["inputRVector": row(0), "inputGVector": row(1), "inputBVector": row(2)])
        baseline = 0
        gain = 1
        usual = 1
    }
}
