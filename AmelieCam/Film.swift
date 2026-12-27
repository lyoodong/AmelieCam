import SwiftUI

/// 영화마다 앱(타깃)이 따로 있고, 어느 앱인지는 타깃의 컴파일 조건으로 정해진다.
enum Film {
#if FILM_TNO // 중경삼림: 청록과 주황
    static let lut = "ChungkingExpress2"
    static let colors = [Color(red: 0.25, green: 0.71, blue: 0.64), Color(red: 0.96, green: 0.57, blue: 0.24)]
#elseif FILM_GNR // 아멜리에: 초록과 빨강
    static let lut = "Amelie2"
    static let colors = [Color(red: 0.42, green: 0.75, blue: 0.29), Color(red: 0.91, green: 0.28, blue: 0.23)]
#elseif FILM_PNY // 라라랜드: 보라와 노랑
    static let lut = "LaLaLand2"
    static let colors = [Color(red: 0.56, green: 0.45, blue: 0.91), Color(red: 0.95, green: 0.86, blue: 0.29)]
#else
#error("타깃의 SWIFT_ACTIVE_COMPILATION_CONDITIONS에 FILM_TNO, FILM_GNR, FILM_PNY 중 하나가 필요합니다")
#endif

    /// 아이콘처럼 두 대표색이 가운데에서 넘어간다. 어두운 장면에서도 보이도록 아이콘보다 밝다.
    static let gradient = LinearGradient(
        stops: [.init(color: colors[0], location: 0.35), .init(color: colors[1], location: 0.65)],
        startPoint: .leading, endPoint: .trailing)
}

enum FrameRatio: String, CaseIterable, Identifiable {
    case fourThree = "4:3"
    case sixteenNine = "16:9"

    var id: Self { self }
    var longSide: Int32 { self == .fourThree ? 4 : 16 }
    var shortSide: Int32 { self == .fourThree ? 3 : 9 }
    /// 세로 화면에서의 가로÷세로.
    var portraitAspect: CGFloat { CGFloat(shortSide) / CGFloat(longSide) }
}
