import CoreGraphics

/// 가로 촬영 화면의 배치. 좌표는 화면 전체의 좌상단 기준이다.
/// 왼쪽에 프레임을 두른 프리뷰, 오른쪽에 비율 토글과 버튼 세로줄이 있다.
struct CameraLayout {
    /// 저장하는 사진에서 검은 띠를 뺀 부분만 보이게 키우는 배율.
    static let unframed = CGFloat(1 + 2 * FG_FRAME_BAR)

    /// 화면 위아래 여백을 띠로 쓰는 검은 프레임.
    let frame: CGRect
    /// 프레임 안의 프리뷰.
    let photo: CGRect
    /// 프리뷰 위아래 끝이 검은색으로 사라지는 폭.
    let soft: CGFloat
    let ratioPicker: CGPoint
    let grid: CGPoint
    let shutter: CGPoint
    let album: CGPoint
    let version: CGPoint
    let motion: CGPoint
    /// 물방울이 지나가는 영역.
    let dropArea: CGRect

    /// `leading`은 다이내믹 아일랜드를 피하는 왼쪽 안전 영역, `aspect`는 사진의 가로÷세로.
    init(size: CGSize, leading: CGFloat, aspect: CGFloat) {
        let column = size.width - 94, middle = size.height / 2
        let left = max(leading, 16), right = size.width - 208
        // 띠까지 합쳐 화면 높이를 채운다. 폭이 모자란 작은 아이폰에서만 줄어든다.
        let height = min(size.height / Self.unframed, (right - left + 8) / aspect)
        let width = height * aspect
        photo = CGRect(x: (left + right - width) / 2, y: middle - height / 2, width: width, height: height)
        frame = photo.insetBy(dx: -width * CGFloat(FG_FRAME_LINE), dy: -height * CGFloat(FG_FRAME_BAR))
        soft = width * CGFloat(FG_FRAME_SOFT)
        ratioPicker = CGPoint(x: size.width - 174, y: middle)
        grid = CGPoint(x: column, y: 60)
        shutter = CGPoint(x: column, y: middle)
        album = CGPoint(x: column, y: size.height - 60)
        version = CGPoint(x: size.width - 34, y: 60)
        motion = CGPoint(x: size.width - 34, y: 104)
        let start = CGPoint(x: (photo.maxX - 4).rounded(.down), y: (photo.maxY - 106).rounded(.down))
        dropArea = CGRect(x: start.x, y: start.y, width: column + 48 - start.x, height: size.height - start.y)
    }

    /// 프리뷰의 얇은 옆 선까지 방울이 덮도록 오른쪽 끝을 2 안쪽으로 잡는다.
    var drop: pd_layout {
        pd_layout(left: Float(photo.minX), top: Float(photo.minY), right: Float(photo.maxX - 2),
                  bottom: Float(photo.maxY), button_x: Float(album.x), button_y: Float(album.y))
    }
}
