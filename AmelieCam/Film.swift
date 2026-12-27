import CoreGraphics

/// 영화마다 앱(타깃)이 따로 있고, 어느 앱인지는 타깃의 컴파일 조건으로 정해진다.
enum Film {
#if FILM_TNO // 중경삼림: 청록과 주황
    static let lut = "ChungkingExpress2"
#elseif FILM_GNR // 아멜리에: 초록과 빨강
    static let lut = "Amelie3"
#elseif FILM_PNY // 라라랜드: 보라와 노랑
    static let lut = "LaLaLand2"
#else
#error("타깃의 SWIFT_ACTIVE_COMPILATION_CONDITIONS에 FILM_TNO, FILM_GNR, FILM_PNY 중 하나가 필요합니다")
#endif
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
