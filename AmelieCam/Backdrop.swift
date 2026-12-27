import SwiftUI

/// 프리뷰에서 뽑은 배경색. 값은 Display P3(0~1)이다.
struct BackdropColors: Equatable {
    var top: SIMD3<Double>
    var bottom: SIMD3<Double>

    static let initial = BackdropColors(top: SIMD3(0.12, 0.12, 0.14), bottom: SIMD3(0.03, 0.03, 0.04))

    /// 위쪽 절반의 색으로 화면 위를, 전체의 색으로 화면 아래를 칠한다.
    /// 흰 글씨가 늘 읽히도록 밝기는 장면과 관계없이 고정한다.
    init(sampling pixels: Pixels) {
        let columns = 24, rows = 32
        var upper = SIMD4<Double>.zero, whole = SIMD4<Double>.zero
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
                    if row < rows / 2 { upper += sample }
                }
            }
        }
        top = Self.darkened(upper, brightness: 0.32)
        bottom = Self.darkened(whole, brightness: 0.07)
    }

    private init(top: SIMD3<Double>, bottom: SIMD3<Double>) {
        self.top = top
        self.bottom = bottom
    }

    private static func darkened(_ sum: SIMD4<Double>, brightness: Double) -> SIMD3<Double> {
        let mean = SIMD3<Double>(sum.x, sum.y, sum.z) / sum.w
        let gray = SIMD3<Double>(repeating: mean.sum() / 3)
        let boosted: SIMD3<Double> = gray + (mean - gray) * 1.4
        let vivid = boosted.clamped(lowerBound: .zero, upperBound: .one)
        let scale: Double = brightness / max(vivid.max(), 0.01)
        return vivid * scale
    }

    func isClose(to other: BackdropColors) -> Bool {
        let limit = 0.008
        let topChange: SIMD3<Double> = top - other.top, bottomChange: SIMD3<Double> = bottom - other.bottom
        return max(topChange.max(), -topChange.min(), bottomChange.max(), -bottomChange.min()) < limit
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
            .fill(color(backdrop.colors.bottom))
            .overlay {
                Rectangle()
                    .fill(color(backdrop.colors.top))
                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom))
            }
            .animation(.easeInOut(duration: 1.2), value: backdrop.colors)
            // 이음매 없이 반복되는 종이 무늬. 투명도가 들어 있는 그림이라 색 위에 그대로 얹는다.
            .overlay { Image(decorative: "Paper").resizable(resizingMode: .tile) }
    }

    private func color(_ value: SIMD3<Double>) -> Color {
        Color(.displayP3, red: value.x, green: value.y, blue: value.z)
    }
}
