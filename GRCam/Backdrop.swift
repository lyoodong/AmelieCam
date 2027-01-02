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

    /// 색이 퍼지는 거리. 프리뷰에서 화면 끝까지의 거리에 대한 비율이고, 그 바깥은 고르게 어둡다. 버튼 쪽으로 덜 번지게 절반으로 둔다.
    private static let reach = 0.5
    /// 퍼진 색이 끝나는 곳에서 덮는 검은색의 진하기.
    private static let shade = Color.black.opacity(1 - BackdropColor.far / BackdropColor.near)

    var body: some View {
        let value = backdrop.color.value
        // 단색 위에 검은 그라데이션을 덮어 색만 부드럽게 바꾼다.
        Color(.displayP3, red: value.x, green: value.y, blue: value.z)
            .animation(.easeInOut(duration: 1.2), value: backdrop.color)
            .overlay {
                HStack(spacing: 0) {
                    Self.fade(from: .trailing, to: .leading).frame(width: max(0, photo.minX))
                    Color.clear.frame(width: photo.width)
                    Self.fade(from: .leading, to: .trailing)
                }
                .animation(.easeInOut(duration: 0.25), value: photo)
            }
    }

    private static func fade(from start: UnitPoint, to end: UnitPoint) -> LinearGradient {
        LinearGradient(stops: [Gradient.Stop(color: .clear, location: 0), Gradient.Stop(color: shade, location: reach)], startPoint: start, endPoint: end)
    }
}
