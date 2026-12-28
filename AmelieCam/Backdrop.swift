import SwiftUI

/// 프리뷰에서 뽑은 배경색. 값은 Display P3(0~1)이다.
struct BackdropColors: Equatable {
    var near: SIMD3<Double>
    var far: SIMD3<Double>

    static let initial = BackdropColors(near: SIMD3(0.12, 0.12, 0.14), far: SIMD3(0.03, 0.03, 0.04))

    /// 왼쪽 절반의 색으로 화면 왼쪽을, 전체의 색으로 화면 오른쪽을 칠한다.
    /// 프리뷰를 보는 데 끼어들지 않도록 밝기는 장면과 관계없이 어둡게 고정한다.
    init(sampling pixels: Pixels) {
        let columns = 32, rows = 24
        var half = SIMD4<Double>.zero, whole = SIMD4<Double>.zero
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
                    let sample = SIMD4<Double>(color * weight, weight)
                    whole += sample
                    if column < columns / 2 { half += sample }
                }
            }
        }
        near = Self.darkened(half, brightness: 0.16)
        far = Self.darkened(whole, brightness: 0.04)
    }

    private init(near: SIMD3<Double>, far: SIMD3<Double>) {
        self.near = near
        self.far = far
    }

    private static func darkened(_ sum: SIMD4<Double>, brightness: Double) -> SIMD3<Double> {
        let mean = SIMD3<Double>(sum.x, sum.y, sum.z) / sum.w
        let scale: Double = brightness / max(mean.max(), 0.01)
        return mean * scale
    }

    func isClose(to other: BackdropColors) -> Bool {
        let limit = 0.004
        let nearChange: SIMD3<Double> = near - other.near, farChange: SIMD3<Double> = far - other.far
        return max(nearChange.max(), -nearChange.min(), farChange.max(), -farChange.min()) < limit
    }
}

/// 배경만 따로 관찰해, 색이 바뀔 때 카메라 화면 전체가 다시 그려지지 않게 한다.
@MainActor
final class Backdrop: ObservableObject {
    /// 프리뷰에서 색을 뽑는 간격(초).
    nonisolated static let interval = 0.5

    @Published private(set) var colors = BackdropColors.initial

    func update(_ new: BackdropColors) {
        if !new.isClose(to: colors) { colors = new }
    }
}

struct BackdropView: View {
    @ObservedObject var backdrop: Backdrop

    var body: some View {
        // 단색 두 장을 겹쳐 색만 부드럽게 바꾼다.
        Rectangle()
            .fill(color(backdrop.colors.far))
            .overlay {
                Rectangle()
                    .fill(color(backdrop.colors.near))
                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .leading, endPoint: .trailing))
            }
            .animation(.easeInOut(duration: 1.2), value: backdrop.colors)
    }

    private func color(_ value: SIMD3<Double>) -> Color {
        Color(.displayP3, red: value.x, green: value.y, blue: value.z)
    }
}
