import SwiftUI

/// 셔터를 누르는 순간의 설정. 처리 중에 바꿔도 이미 찍은 사진에는 영향이 없다.
struct ShotSettings {
    var focal = FocalLength.mm40
    /// 하이라이트 확산 필터. 밝은 빛이 둘레로 번지고 대비가 조금 부드러워진다.
    var usesHDF = true
    /// 노출 보정. GR처럼 1/3 단계이고 정수 3이 +1EV다.
    var exposure = 0
    static let exposureRange = -6...6
    /// 배경 흐림의 세기. 10% 단위다. 100%는 35mm f/1.0 렌즈이고, 실제 GR IIIx(f/2.8)는 30% 정도다.
    var blur = 10
    static let blurRange = 0...10
    /// 눌러서 초점을 맞춘 곳. 카메라 화면 전체 기준 0~1 좌표이고, 누르지 않았으면 nil.
    var focus: CGPoint?
}

/// 35mm 필름으로 환산한 화각. GR III는 28mm, GR IIIx는 40mm다.
enum FocalLength: Int, CaseIterable, Identifiable {
    case mm28 = 28
    case mm40 = 40

    var id: Self { self }
}

/// GR의 사진은 3:2다.
enum Frame {
    static let aspect: CGFloat = 3 / 2

    /// 카메라 화면에서 이 화각이 차지하는 한가운데의 정수 영역. `equivalent`는 카메라 화면 전체의 환산 화각(mm).
    static func area(in extent: CGRect, equivalent: CGFloat, focal: FocalLength) -> CGRect {
        let field = min(1, equivalent / CGFloat(focal.rawValue))
        // 긴 변의 화각을 맞추고, 짧은 변은 3:2로 자른다.
        let width = min((extent.width * field).rounded(), extent.width)
        let height = min((width / aspect).rounded(), extent.height)
        return CGRect(x: extent.minX + ((extent.width - width) / 2).rounded(.down),
                      y: extent.minY + ((extent.height - height) / 2).rounded(.down), width: width, height: height)
    }
}

/// 셔터와 처리 중 표시에 쓰는 두 색. 검은 카메라의 은색 링에서 가져왔다.
enum Accent {
    static let tail = Color(white: 0.42)
    static let head = Color(white: 0.92)
}
