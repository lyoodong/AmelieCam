import ImageIO
import SwiftUI

/// 셔터를 누르는 순간의 설정. 처리 중에 바꿔도 이미 찍은 사진에는 영향이 없다.
struct ShotSettings {
    var focal = FocalLength.mm40
    /// 하이라이트 확산 필터. 밝은 빛이 둘레로 번지고 대비가 조금 부드러워진다.
    var usesHDF = true
    /// 입자의 세기. 10% 단위이고 0이면 끈다.
    var grain = 3
    static let grainRange = 0...10
    /// 리코의 색 위에 입히는 필름 색. nil이면 입히지 않는다.
    var film: Film?
    /// 필름마다 고른 버전. 0이 V1이고, 고르지 않은 필름은 최신 버전이다.
    var versions: [Film: Int] = [:]
    /// 인화지 효과. 흰색이 낮아지고 검정이 떠서 필름을 인화한 것처럼 보인다.
    var usesPrint = false
    /// 임시: RAW로 찍는다. 끄면 아이폰이 처리한 보통 사진으로 찍어 RAW와 비교한다.
    var usesRAW = true
    /// 앞면 카메라로 찍는다.
    var isSelfie = false
    /// 셔터를 누를 때 촬영 화면의 빛의 양. 사진을 이 밝기에 맞춘다.
    var viewLight: gr_levels?

    func version(of film: Film) -> Int { versions[film] ?? film.versionCount - 1 }
}

/// 35mm 필름으로 환산한 화각. GR III는 28mm, GR IIIx는 40mm다.
enum FocalLength: Int, CaseIterable, Identifiable {
    case mm28 = 28
    case mm40 = 40

    var id: Self { self }

    /// 이 화각의 GR 렌즈(f/2.8)가 배경을 흐리는 정도. 1이면 35mm f/1.0 렌즈다.
    /// 초점 거리의 제곱에 비례하고 조리개값에 반비례한다. GR의 센서에서 f/2.8은 풀프레임의 f/4.2와 같다: (화각 ÷ 35)² ÷ 4.2
    var blur: Float { self == .mm28 ? 0.15 : 0.31 }
}

/// 가로 4:3, 세워 찍으면 3:4다. 센서와 같은 비율이라 GR의 3:2보다 위아래가 더 담긴다.
enum Frame {
    static let aspect: CGFloat = 4 / 3

    /// 카메라 화면에서 이 화각이 차지하는 한가운데의 정수 영역. `equivalent`는 카메라 화면 전체의 환산 화각(mm).
    static func area(in extent: CGRect, equivalent: CGFloat, focal: FocalLength) -> CGRect {
        let field = min(1, equivalent / CGFloat(focal.rawValue))
        // 긴 변의 화각을 맞추고, 짧은 변은 화면비로 자른다.
        let width = min((extent.width * field).rounded(), extent.width)
        let height = min((width / aspect).rounded(), extent.height)
        return CGRect(x: extent.minX + ((extent.width - width) / 2).rounded(.down),
                      y: extent.minY + ((extent.height - height) / 2).rounded(.down), width: width, height: height)
    }

    /// 전체에서 차지하는 자리(0~1, 좌상단 원점). Core Image는 원점이 좌하단이다.
    static func share(of area: CGRect, in extent: CGRect) -> CGRect {
        CGRect(x: (area.minX - extent.minX) / extent.width, y: (extent.maxY - area.maxY) / extent.height,
               width: area.width / extent.width, height: area.height / extent.height)
    }

    /// 시계 방향으로 90도씩 `turns`번 돌리는 방향.
    static func orientation(turns: Int) -> CGImagePropertyOrientation {
        switch turns {
        case 1: .right
        case 2: .down
        case 3: .left
        default: .up
        }
    }
}

/// 셔터와 처리 중 표시에 쓰는 두 색. 검은 카메라의 은색 링에서 가져왔다.
enum Accent {
    static let tail = Color(white: 0.42)
    static let head = Color(white: 0.92)
}
