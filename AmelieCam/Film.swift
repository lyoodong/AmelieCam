import SwiftUI

/// 영화마다 앱(타깃)이 따로 있고, 어느 앱인지는 타깃의 컴파일 조건으로 정해진다.
/// `luts`는 버전 순서대로 적는다. 화면의 V1이 첫 번째다.
/// `accents`는 앱 아이콘의 두 상징색이다.
enum Film {
#if FILM_TNO // 중경삼림: 청록과 주황
    static let luts = ["ChungkingExpress", "ChungkingExpress2", "ChungkingExpress3", "ChungkingExpress4", "ChungkingExpress5"]
    static let accents = (tail: color(0x2F8A7A), head: color(0xE68539))
#elseif FILM_GNR // 아멜리에: 초록과 빨강
    static let luts = ["Amelie", "Amelie2", "Amelie3", "Amelie4", "Amelie5", "Amelie6", "Amelie7"]
    static let accents = (tail: color(0x4F9B35), head: color(0xCD4435))
#elseif FILM_PNY // 라라랜드: 보라와 노랑
    static let luts = ["LaLaLand", "LaLaLand2", "LaLaLand3", "LaLaLand4"]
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
    var ratio: FrameRatio = .tall
    /// `Film.luts`에서의 위치. 처음에는 최신 버전을 쓴다.
    var version = Film.luts.count - 1
    /// 끄면 LUT와 엔진이 더하는 색을 모두 뺀다. 밝기, 빛 번짐, 부드러움, 입자는 그대로 입힌다.
    var usesLUT = true
    /// 초점 밖을 렌즈처럼 흐린다.
    var blursBackground = true
    /// 아이폰이 보정하기 전의 RAW로 찍는다.
    var usesRAW = true
    /// 윤곽을 푸는 정도(엔진의 soften). 0.1 단위의 정수라 31은 3.1이다. 작을수록 선명하다.
    var softness = Self.softnessRange.upperBound
    static let softnessRange = 0...31
    /// 필름 입자의 세기. 0.01 단위의 정수라 28은 0.28이다.
    var grain = Self.grainRange.upperBound
    static let grainRange = 10...28
    /// 눌러서 초점을 맞춘 곳. 카메라 화면 전체 기준 0~1 좌표이고, 누르지 않았으면 nil.
    var focus: CGPoint?
}

/// 뷰파인더와 저장하는 사진의 화면비.
enum FrameRatio: String, CaseIterable, Identifiable {
    case tall = "1.43"
    case wide = "2.39"

    var id: Self { self }
    /// 긴 변과 짧은 변의 비. C 엔진이 정수로 계산해 자른다.
    var longSide: Int32 { self == .tall ? 143 : 239 }
    var shortSide: Int32 { 100 }
    /// 가로 화면에서의 가로÷세로.
    var aspect: CGFloat { CGFloat(longSide) / CGFloat(shortSide) }
}
