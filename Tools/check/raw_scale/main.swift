// 맥에서 앱과 똑같이 아이폰 RAW를 풀고 현상해, 밝기가 PC에서 계산한 값과 같은지 본다. 자동 빌드에서 돌린다.
// 사용법: raw_scale 사진.dng PC에서_잰_중간값 PC에서_잰_상위1%
import CoreImage
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4, let data = FileManager.default.contents(atPath: arguments[1]),
      let photo = LinearPhoto(raw: data) else {
    print("::warning::RAW를 열지 못했습니다.")
    exit(1)
}
let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!])
let extent = photo.image.extent
var pixels = LinearPixels(width: Int(extent.width), height: Int(extent.height))
let image = photo.image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
let rowBytes = pixels.width * 8, bounds = CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
pixels.data.withUnsafeMutableBytes {
    context.render(image, toBitmap: $0.baseAddress!, rowBytes: rowBytes, bounds: bounds,
                   format: .RGBAh, colorSpace: LinearPixels.colorSpace)
}
let levels = pixels.levels
guard let developed = GREngine.develop(pixels, gain: photo.gain, hdf: 0) else { exit(1) }
var sums = [0, 0, 0]
for index in stride(from: 0, to: developed.data.count, by: 4 * 97) {
    for channel in 0..<3 { sums[channel] += Int(developed.data[index + channel]) }
}
let count = Double((developed.data.count + 4 * 97 - 1) / (4 * 97))
let mean = sums.map { String(format: "%.0f", Double($0) / count) }.joined(separator: " ")
print(String(format: "::notice title=RAW 밝기::%d×%d, 기준 노출 %.2f, 배율 %.2f, 중간값 %.4f (PC %@), 상위 1%% %.3f (PC %@), 현상한 평균 ",
             pixels.width, pixels.height, photo.baseline, photo.gain, levels.middle, arguments[2], levels.high, arguments[3]) + mean)
