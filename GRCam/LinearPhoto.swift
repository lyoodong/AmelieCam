import CoreImage

/// 톤을 입히기 전, 빛의 양 그대로 펼친 사진.
struct LinearPhoto {
    /// GR의 RAW에 적힌 기준 노출(EV). 밝기 곡선은 이만큼 어둡게 찍힌 센서 값에서 쟀다.
    private static let referenceExposure: Float = -0.506

    /// 아이폰은 같은 장면을 GR보다 밝게 찍는다. 기준 노출만 맞추면 하늘이 날아가고 검정이 떠서 RAW에는 이만큼 더 곱한다.
    static let rawBrightness: Float = 0.6

    /// 촬영 화면이 남기는 채도. gr_engine.c의 VIEW_COLOR와 같은 값이다.
    private static let viewColor: CGFloat = 0.67

    let image: CIImage
    /// RAW에 적힌 기준 노출(EV).
    let baseline: Float
    /// 빛의 양에 곱해 GR과 기준 노출을 맞추는 값. 거리를 추정하는 그림은 이 밝기로 만든다.
    let gain: Float
    /// 저장하는 사진에만 더 곱하는 값.
    let brightness: Float

    /// RAW를 톤 보정 없이 푼다. 아이폰이 윤곽을 세우고 어두운 곳을 밝히는 처리는 모두 끈다.
    init?(raw data: Data) {
        guard let raw = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else { return nil }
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
        brightness = Self.rawBrightness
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
        gain = ViewTone.gain * Self.rawBrightness
        brightness = 1
    }
}
