import SwiftUI

/// 프리뷰에서 뽑은 배경색. 값은 Display P3(0~1)이다.
struct BackdropColor: Equatable {
    static let initial = BackdropColor(value: SIMD3(0.19, 0.19, 0.21))

    let value: SIMD3<Double>

    private init(value: SIMD3<Double>) { self.value = value }

    /// 장면에서 뽑은 색과 회색을 반씩 섞는다.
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
        let gray: Double = mean.sum() / 3
        let scale: Double = 0.24 / max(mean.max(), 0.01)
        let mixed: SIMD3<Double> = (mean + gray) * 0.5
        value = mixed * scale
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

/// 검은 프레임의 양옆에서 가장 밝고, 화면의 양 끝으로 갈수록 어두워지는 배경.
struct BackdropView: View {
    @ObservedObject var backdrop: Backdrop
    /// 검은 프레임의 자리.
    let framed: CGRect

    /// 화면 끝에서 덮는 검은색의 진하기. 밝기가 24%에서 5%로 내려간다.
    private static let shade = Color.black.opacity(1 - 0.05 / 0.24)

    var body: some View {
        let value = backdrop.color.value
        // 단색 위에 검은 그라데이션을 덮어 색만 부드럽게 바꾼다.
        Color(.displayP3, red: value.x, green: value.y, blue: value.z)
            .animation(.easeInOut(duration: 1.2), value: backdrop.color)
            .overlay {
                HStack(spacing: 0) {
                    LinearGradient(colors: [Self.shade, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: max(0, framed.minX))
                    Color.clear.frame(width: framed.width)
                    LinearGradient(colors: [.clear, Self.shade], startPoint: .leading, endPoint: .trailing)
                }
                .animation(.easeInOut(duration: 0.25), value: framed)
            }
    }
}
