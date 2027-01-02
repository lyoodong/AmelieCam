import SwiftUI

/// 프리뷰에서 뽑은 배경색. 값은 Display P3(0~1)이다.
struct BackdropColor: Equatable {
    static let initial = BackdropColor(value: SIMD3(0.19, 0.19, 0.21))

    let value: SIMD3<Double>

    private init(value: SIMD3<Double>) { self.value = value }

    /// 프리뷰의 양옆에서의 밝기와, 화면 양 끝에서의 밝기.
    static let near = 0.32, far = 0.07
    /// 뽑은 색을 이만큼 진하게 한다. 1이면 그대로다.
    private static let vividness = 1.4

    /// 장면에서 뽑은 색을 진하게 한다.
    /// 프리뷰를 보는 데 끼어들지 않도록 밝기는 장면과 관계없이 어둡게 고정한다.
    init(sampling pixels: Pixels) {
        let columns = 32, rows = 24
        var sum = SIMD4<Double>.zero
        pixels.data.withUnsafeBytes { raw in
            for row in 0..<rows {
                for column in 0..<columns {
                    let x = (2 * column + 1) * pixels.width / (2 * columns)
                    let y = (2 * row + 1) * pixels.height / (2 * rows)
                    let offset = (y * pixels.width + x) * 4
                    let bytes = SIMD3<Double>(Double(raw[offset]), Double(raw[offset + 1]), Double(raw[offset + 2]))
                    let color: SIMD3<Double> = bytes / 255
                    // 색이 뚜렷한 곳을 더 반영해 회색으로 뭉개지지 않게 한다.
                    let weight: Double = 0.05 + color.max() - color.min()
                    sum += SIMD4<Double>(color * weight, weight)
                }
            }
        }
        let mean: SIMD3<Double> = SIMD3<Double>(sum.x, sum.y, sum.z) / sum.w
        let gray = SIMD3<Double>(repeating: mean.sum() / 3)
        let boosted: SIMD3<Double> = gray + (mean - gray) * Self.vividness
        let vivid = boosted.clamped(lowerBound: .zero, upperBound: .one)
        let scale: Double = Self.near / max(vivid.max(), 0.01)
        value = vivid * scale
    }

    func isClose(to other: BackdropColor) -> Bool {
        let change: SIMD3<Double> = value - other.value
        return max(change.max(), -change.min()) < 0.004
    }
}

/// 배경만 따로 관찰해, 색이 바뀔 때 카메라 화면 전체가 다시 그려지지 않게 한다.
@MainActor
final class Backdrop: ObservableObject {
    /// 프리뷰에서 색을 뽑는 간격(초).
    nonisolated static let interval = 0.5

    @Published private(set) var color = BackdropColor.initial

    func update(_ new: BackdropColor) {
        if !new.isClose(to: color) { color = new }
    }
}

/// 프리뷰의 양옆에서 가장 밝고, 화면의 양 끝으로 갈수록 어두워지는 배경.
struct BackdropView: View {
    @ObservedObject var backdrop: Backdrop
    /// 프리뷰의 자리.
    let photo: CGRect

    /// 색이 퍼지는 거리. 프리뷰에서 화면 끝까지의 거리에 대한 비율이고, 그 바깥은 고르게 어둡다.
    /// 끝으로 갈수록 천천히 사라지게 해서, 화면 끝까지 고르게 퍼질 때의 절반만 밝으면서도 끊긴 자리가 보이지 않는다.
    private static let reach = 0.8
    /// 프리뷰 옆에서 퍼진 색이 끝나는 곳까지, 그 위에 덮는 검은색의 진하기.
    private static let shades: [Gradient.Stop] = (0...12).map { step in
        let place = Double(step) / 12, left = (1 - place) * (1 - place)
        return Gradient.Stop(color: .black.opacity((1 - BackdropColor.far / BackdropColor.near) * (1 - left)), location: reach * place)
    }

    var body: some View {
        let value = backdrop.color.value
        // 단색 위에 검은 그라데이션을 덮어 색만 부드럽게 바꾼다.
        Color(.displayP3, red: value.x, green: value.y, blue: value.z)
            .animation(.easeInOut(duration: 1.2), value: backdrop.color)
            .overlay {
                HStack(spacing: 0) {
                    LinearGradient(stops: Self.shades, startPoint: .trailing, endPoint: .leading)
                        .frame(width: max(0, photo.minX))
                    Color.clear.frame(width: photo.width)
                    LinearGradient(stops: Self.shades, startPoint: .leading, endPoint: .trailing)
                }
                .animation(.easeInOut(duration: 0.25), value: photo)
            }
    }
}
