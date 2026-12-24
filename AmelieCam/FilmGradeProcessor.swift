import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Metal

/// 프리뷰와 최종 사진이 공유하는 필름 룩.
/// 반경·입자 크기는 모두 이미지 긴 변에 비례하므로 해상도가 달라도 같은 인상을 준다.
final class FilmGradeProcessor {
    let context: CIContext
    let outputColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let lutColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let lut: CubeLUT

    init(device: MTLDevice, lut: CubeLUT) {
        self.lut = lut
        context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
            .cacheIntermediates: false
        ])
    }

    func apply(to input: CIImage) -> CIImage {
        let extent = input.extent
        let scale = max(extent.width, extent.height) / 4032 // 12MP 긴 변 기준

        let softened = blur(input, radius: 0.8 * scale)
        let graded = grade(softened)
        let glowing = addGlow(to: graded, from: softened, scale: scale)
        return addGrain(to: glowing, scale: scale).cropped(to: extent)
    }

    /// 룩을 적용하고 크롭해 HEIF로 인코딩한다. 촬영 메타데이터는 유지한다.
    func encodePhoto(_ photoData: Data, metadata: [String: Any], framing: Framing) -> (data: Data, thumbnail: CGImage?)? {
        guard let source = CIImage(data: photoData, options: [.applyOrientationProperty: true]) else { return nil }

        var properties = metadata
        // 픽셀을 이미 바로 세웠으므로 방향 태그를 초기화한다.
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        properties[kCGImagePropertyMakerAppleDictionary as String] = nil

        let result = apply(to: source)
            .cropped(to: framing.cropRect(in: source.extent))
            .settingProperties(properties)

        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let representation = context.heifRepresentation(of: result, format: .RGBA8, colorSpace: outputColorSpace, options: [quality: 0.92])
            ?? context.jpegRepresentation(of: result, colorSpace: outputColorSpace, options: [quality: 0.92])
        guard let encoded = representation else { return nil }

        let factor = 240 / max(result.extent.width, result.extent.height)
        let small = result.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        return (encoded, context.createCGImage(small, from: small.extent.integral))
    }

    // MARK: - 단계별 필터

    private func blur(_ image: CIImage, radius: CGFloat) -> CIImage {
        guard radius > 0.2 else { return image }
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = image.clampedToExtent()
        filter.radius = Float(radius)
        return filter.outputImage!.cropped(to: image.extent)
    }

    private func grade(_ image: CIImage) -> CIImage {
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = image
        filter.cubeDimension = Float(lut.dimension)
        filter.cubeData = lut.data
        filter.colorSpace = lutColorSpace
        return filter.outputImage!
    }

    /// 넓고 옅은 금빛 블룸 + 좁고 붉은 할레이션을 스크린으로 더한다.
    private func addGlow(to image: CIImage, from source: CIImage, scale: CGFloat) -> CIImage {
        // 선형광 휘도 0.6 이상만 부드럽게 분리
        let gain: CGFloat = 2.5
        let luma = CIVector(x: 0.2126 * gain, y: 0.7152 * gain, z: 0.0722 * gain, w: 0)
        let highlights = source
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": luma, "inputGVector": luma, "inputBVector": luma,
                "inputBiasVector": CIVector(x: -0.6 * gain, y: -0.6 * gain, z: -0.6 * gain, w: 0)
            ])
            .applyingFilter("CIColorClamp")

        let bloom = tint(blur(highlights, radius: 60 * scale), red: 0.16, green: 0.13, blue: 0.07)
        let halation = tint(blur(highlights, radius: 18 * scale), red: 0.30, green: 0.06, blue: 0.01)
        return screen(halation, over: screen(bloom, over: image))
    }

    private func tint(_ image: CIImage, red: CGFloat, green: CGFloat, blue: CGFloat) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: green, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0)
        ])
    }

    private func screen(_ top: CIImage, over bottom: CIImage) -> CIImage {
        top.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: bottom])
    }

    /// 중간 회색 중심의 흑백 노이즈를 지각(감마) 공간에서 소프트라이트로 합성한다.
    private func addGrain(to image: CIImage, scale: CGFloat) -> CIImage {
        let grainSize = max(1, 2.2 * scale)
        let strength: CGFloat = 0.35
        let weight = CIVector(x: strength / 3, y: strength / 3, z: strength / 3, w: 0)
        let bias = 0.5 - strength / 2

        let noise = CIFilter.randomGenerator().outputImage!
            .transformed(by: CGAffineTransform(translationX: CGFloat(Int.random(in: -512...0)),
                                               y: CGFloat(Int.random(in: -512...0))))
            .transformed(by: CGAffineTransform(scaleX: grainSize, y: grainSize))
            .settingAlphaOne(in: image.extent)
            .cropped(to: image.extent)
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": weight, "inputGVector": weight, "inputBVector": weight,
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)
            ])

        return noise
            .applyingFilter("CISoftLightBlendMode", parameters: [
                kCIInputBackgroundImageKey: image.applyingFilter("CILinearToSRGBToneCurve")
            ])
            .applyingFilter("CISRGBToneCurveToLinear")
    }
}
