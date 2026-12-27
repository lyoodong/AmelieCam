import CoreGraphics

/// rawValue는 LUT 파일 이름(확장자 제외)이다.
enum Look: String, CaseIterable, Identifiable {
    case amelie = "Amelie"
    case amelie2 = "Amelie2"
    case chungkingExpress = "ChungkingExpress"
    case chungkingExpress2 = "ChungkingExpress2"
    case callMeByYourName = "CallMeByYourName"
    case laLaLand = "LaLaLand"
    case laLaLand2 = "LaLaLand2"

    var id: Self { self }

    var title: String {
        switch self {
        case .amelie: "아멜리에"
        case .amelie2: "아멜리에 2"
        case .chungkingExpress: "중경삼림"
        case .chungkingExpress2: "중경삼림 2"
        case .callMeByYourName: "콜 미 바이 유어 네임"
        case .laLaLand: "라라랜드"
        case .laLaLand2: "라라랜드 2"
        }
    }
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

/// 셔터를 누른 순간의 설정. 처리 중에 룩이나 비율, 버전을 바꿔도 찍은 사진에는 영향이 없다.
struct ShotSettings {
    var look: Look = .amelie
    var ratio: FrameRatio = .fourThree
    var version: LookVersion = .latest
}
