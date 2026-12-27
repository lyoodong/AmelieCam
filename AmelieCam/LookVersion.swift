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
    /// 프리뷰의 입자 무늬가 1초에 바뀌는 횟수. nil이면 프레임마다 바뀐다.
    var previewGrainRate: Double?

    var name: String { "v\(id)" }
    var isLatest: Bool { id == Self.latest.id }

    func lutName(for look: Look) -> String { luts[look] ?? look.rawValue }

    static let latest = all[0]

    /// 최신순.
    static let all: [LookVersion] = [
        LookVersion(id: 9, date: "2026-12-27", title: "즉석 사진처럼 바랜 느낌",
                    detail: "중간톤에 누런빛, 바랜 파랑, 부드러운 윤곽과 빛 번짐. 프리뷰 입자는 천천히 바뀌고 v8의 70% 세기로 보임. 아멜리에 2 추가",
                    previewGrainRate: 6),
        LookVersion(id: 8, date: "2026-12-27", title: "시네틴트식 비네팅",
                    detail: "모서리만 깊게 어둡게. 흰색은 낮추고 검정은 살짝 띄운 필름 프린트 느낌과 굵은 입자. 아멜리에는 색을 더 과감하게")
    ]
}
