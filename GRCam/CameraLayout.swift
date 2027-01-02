import CoreGraphics

/// 가로 촬영 화면의 배치. 좌표는 가로로 든 화면 전체의 좌상단 기준이다.
/// 앱은 세로 고정이고, CameraScreen이 이 화면을 통째로 돌려서 그린다.
/// BDNM T&O 1.0(5.1)의 배치를 따른다. 왼쪽에 검은 프레임을 두른 프리뷰가 있고, 오른쪽에 버튼이 두 줄로 선다.
/// 왼쪽 줄은 HDF, 화각, 카메라 전환이고, 오른쪽 줄은 격자, 셔터, 찍은 사진이다.
struct CameraLayout {
    /// 띠의 두께 ÷ 사진의 높이(393pt 화면에서 32pt)와, 양옆 선의 두께 ÷ 사진의 폭.
    private static let bar: CGFloat = 0.0973, line: CGFloat = 0.0025

    /// 화면 위아래 여백을 띠로 쓰는 검은 프레임. 화면에만 있고 저장하는 사진에는 넣지 않는다.
    let frame: CGRect
    /// 프레임 안의 프리뷰.
    let photo: CGRect
    let hdf: CGPoint
    let focal: CGPoint
    let flip: CGPoint
    let grid: CGPoint
    let shutter: CGPoint
    let album: CGPoint
    let look: CGPoint

    /// `leading`은 다이내믹 아일랜드를 피하는 왼쪽 안전 영역, `aspect`는 사진의 가로÷세로.
    init(size: CGSize, leading: CGFloat, aspect: CGFloat) {
        let outer = size.width - 94, inner = size.width - 174, middle = size.height / 2
        let left = max(leading, 16), right = size.width - 208
        // 띠까지 합쳐 화면 높이를 채운다. 폭이 모자란 작은 아이폰에서만 줄어든다.
        let height = min(size.height / (1 + 2 * Self.bar), (right - left + 8) / aspect)
        let width = height * aspect
        photo = CGRect(x: (left + right - width) / 2, y: middle - height / 2, width: width, height: height)
        frame = photo.insetBy(dx: -width * Self.line, dy: -height * Self.bar)
        hdf = CGPoint(x: inner, y: 60)
        focal = CGPoint(x: inner, y: middle)
        flip = CGPoint(x: inner, y: size.height - 60)
        grid = CGPoint(x: outer, y: 60)
        shutter = CGPoint(x: outer, y: middle)
        album = CGPoint(x: outer, y: size.height - 60)
        look = CGPoint(x: size.width - 34, y: 60)
    }
}
