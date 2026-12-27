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
    /// 프리뷰의 입자 무늬가 1초에 바뀌는 횟수.
    var previewGrainRate = 6.0

    var name: String { "v\(id)" }
    var isLatest: Bool { id == Self.latest.id }

    func lutName(for look: Look) -> String { luts[look] ?? look.rawValue }

    static let latest = all[0]

    /// 최신순.
    static let all: [LookVersion] = [
        LookVersion(id: 10, date: "2026-12-27", title: "음악 플레이어 같은 화면",
                    detail: "둥근 프리뷰, 장면을 따라 바뀌는 배경색, 4:3과 16:9 비율. 셀카 삭제")
    ]
}
