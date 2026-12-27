/// rawValue는 LUT 파일 이름(확장자 제외)이다.
enum Look: String, CaseIterable, Identifiable {
    case amelie = "Amelie"
    case chungkingExpress = "ChungkingExpress"
    case callMeByYourName = "CallMeByYourName"
    case laLaLand = "LaLaLand"
    case instantFilm = "InstantFilm"

    var id: Self { self }

    var title: String {
        switch self {
        case .amelie: "아멜리에"
        case .chungkingExpress: "중경삼림"
        case .callMeByYourName: "콜 미 바이 유어 네임"
        case .laLaLand: "라라랜드"
        case .instantFilm: "즉석 필름"
        }
    }
}

/// 셔터를 누른 순간의 설정. 처리 중에 룩이나 버전을 바꿔도 찍은 사진에는 영향이 없다.
struct ShotSettings {
    var look: Look = .amelie
    var version: LookVersion = .latest
}
