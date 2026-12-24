/// 색과 효과의 변경 기록. 앱에서 지난 버전을 골라 그때의 결과로 찍을 수 있다.
///
/// 색이나 효과를 바꿀 때는
/// 1. 바뀌는 LUT의 이전 파일을 `이름_v번호.cube`로 남겨 프로젝트에 넣고, 지난 버전의 `luts`에 적는다.
/// 2. film_engine.c의 `VERSIONS` 끝에 효과 강도를 추가한다.
/// 3. `all` 맨 앞에 새 버전을 추가한다.
struct LookVersion: Identifiable {
    /// film_engine.c의 효과 버전과 같은 번호.
    let id: Int
    let date: String
    let title: String
    let detail: String
    /// 최신 LUT와 다른 파일을 쓰는 룩만 적는다.
    var luts: [Look: String] = [:]

    var name: String { "v\(id)" }
    var isLatest: Bool { id == Self.latest.id }

    func lutName(for look: Look) -> String { luts[look] ?? look.rawValue }

    static let latest = all[0]

    /// 최신순.
    static let all: [LookVersion] = [
        LookVersion(id: 8, date: "2026-12-24", title: "시네틴트식 비네팅",
                    detail: "가운데는 그대로 두고 모서리만 깊게 어둡게. 나머지는 v7과 같음"),
        LookVersion(id: 7, date: "2026-12-24", title: "필름 프린트 느낌 (시네틴트 참고)",
                    detail: "흰색은 낮추고 검정은 살짝 띄움, 진한 색을 차분하게, 입자는 더 굵고 선명하게"),
        LookVersion(id: 6, date: "2026-12-24", title: "명암 제거, 비네팅 약하게",
                    detail: "룩 본래의 밝기와 색감으로 되돌리고 모서리만 살짝 어둡게"),
        LookVersion(id: 5, date: "2026-12-24", title: "밤 불빛 번짐 제거",
                    detail: "명암과 비네팅은 v4와 같음"),
        LookVersion(id: 4, date: "2026-12-24", title: "명암·비네팅·밤 불빛 번짐 추가",
                    detail: "중간 밝기를 누르고 모서리를 어둡게, 밤 불빛에 붉은 번짐"),
        LookVersion(id: 3, date: "2026-12-24", title: "LUT 3종 조정",
                    detail: "콜 미 바이 유어 네임은 더 진하게, 중경삼림·라라랜드는 형광빛 파랑 제거"),
        LookVersion(id: 2, date: "2026-12-24", title: "콜 미 바이 유어 네임 청량하게",
                    detail: "누런 톤에서 맑은 하늘과 싱그러운 녹색으로",
                    luts: [.chungkingExpress: "ChungkingExpress_v1", .callMeByYourName: "CallMeByYourName_v2",
                           .laLaLand: "LaLaLand_v1"]),
        LookVersion(id: 1, date: "2026-12-24", title: "룩 4종 첫 버전",
                    detail: "아멜리에, 중경삼림, 콜 미 바이 유어 네임, 라라랜드",
                    luts: [.chungkingExpress: "ChungkingExpress_v1", .callMeByYourName: "CallMeByYourName_v1",
                           .laLaLand: "LaLaLand_v1"])
    ]
}
