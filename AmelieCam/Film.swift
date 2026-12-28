import SwiftUI

/// 영화마다 앱(타깃)이 따로 있고, 어느 앱인지는 타깃의 컴파일 조건으로 정해진다.
/// `luts`는 버전 순서대로 적는다. 화면의 V1이 첫 번째다.
/// `accents`는 앱 아이콘의 두 상징색이다.
enum Film {
#if FILM_TNO // 중경삼림: 청록과 주황
    static let luts = ["ChungkingExpress", "ChungkingExpress2"]
    static let accents = (tail: color(0x2F8A7A), head: color(0xE68539))
#elseif FILM_GNR // 아멜리에: 초록과 빨강
    static let luts = ["Amelie", "Amelie2", "Amelie3", "Amelie4"]
    static let accents = (tail: color(0x4F9B35), head: color(0xCD4435))
#elseif FILM_PNY // 라라랜드: 보라와 노랑
    static let luts = ["LaLaLand", "LaLaLand2"]
    static let accents = (tail: color(0x7A62CF), head: color(0xDCC23C))
#else
#error("타깃의 SWIFT_ACTIVE_COMPILATION_CONDITIONS에 FILM_TNO, FILM_GNR, FILM_PNY 중 하나가 필요합니다")
#endif

    private static func color(_ hex: Int) -> Color {
        Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// 셔터를 누르는 순간의 설정. 처리 중에 바꿔도 이미 찍은 사진에는 영향이 없다.
struct ShotSettings {
    var ratio: FrameRatio = .fourThree
    /// `Film.luts`에서의 위치. 처음에는 최신 버전을 쓴다.
    var version = Film.luts.count - 1
    var motion: ShotMotion = .drop
    /// 누르는 순간의 프리뷰와 아이콘을 돌린 각도. 사진이 버튼으로 가는 동작에 쓴다.
    var still: CGImage?
    var angle = 0.0
}

/// 임시: 촬영한 사진이 찍은 사진 버튼으로 가는 동작. 하나로 정하면 고르는 버튼과 나머지 동작을 없앤다.
enum ShotMotion: String {
    case drop, wind

    var name: String { self == .drop ? "물방울" : "필름" }
    var other: ShotMotion { self == .drop ? .wind : .drop }
}

enum FrameRatio: String, CaseIterable, Identifiable {
    case fourThree = "4:3"
    case sixteenNine = "16:9"

    var id: Self { self }
    var longSide: Int32 { self == .fourThree ? 4 : 16 }
    var shortSide: Int32 { self == .fourThree ? 3 : 9 }
    /// 가로 화면에서의 가로÷세로.
    var aspect: CGFloat { CGFloat(longSide) / CGFloat(shortSide) }
}
