import CoreGraphics

/// 가로 촬영 화면의 배치. 좌표는 화면 전체의 좌상단 기준이다.
/// 왼쪽에 프리뷰, 오른쪽에 비율 토글과 버튼 세로줄이 있다.
struct CameraLayout {
    /// 화면 높이에서 프리뷰가 차지하는 비율. 393pt 화면에서 위아래 여백이 32pt다.
    private static let fill: CGFloat = 0.8371

    /// 프리뷰의 자리.
    let photo: CGRect
    let ratioPicker: CGPoint
    let grid: CGPoint
    let shutter: CGPoint
    let album: CGPoint
    let version: CGPoint

    /// `leading`은 다이내믹 아일랜드를 피하는 왼쪽 안전 영역, `aspect`는 사진의 가로÷세로.
    init(size: CGSize, leading: CGFloat, aspect: CGFloat) {
        let column = size.width - 94, middle = size.height / 2
        let left = max(leading, 16), right = size.width - 208
        // 폭이 모자란 작은 아이폰에서만 줄어든다.
        let height = min(size.height * Self.fill, (right - left + 8) / aspect)
        let width = height * aspect
        photo = CGRect(x: (left + right - width) / 2, y: middle - height / 2, width: width, height: height)
        ratioPicker = CGPoint(x: size.width - 174, y: middle)
        grid = CGPoint(x: column, y: 60)
        shutter = CGPoint(x: column, y: middle)
        album = CGPoint(x: column, y: size.height - 60)
        version = CGPoint(x: size.width - 34, y: 60)
    }
}
