import CoreGraphics

/// 가로 촬영 화면의 배치. 좌표는 가로로 든 화면 전체의 좌상단 기준이다.
/// 앱은 세로 고정이고, CameraScreen이 이 화면을 통째로 돌려서 그린다.
/// 왼쪽에 뷰파인더, 오른쪽에 화면비 스위치, 작은 버튼 세 개, 질감 슬라이더 두 개, 셔터가 있다.
struct CameraLayout {
    /// 화면 높이에서 위아래 여백 하나가 차지하는 비율. 393pt 화면에서 32pt다.
    private static let margin: CGFloat = 32 / 393
    /// 버튼 묶음의 폭과 화면 오른쪽 끝에서의 거리.
    static let panelWidth: CGFloat = 148
    private static let panelMargin: CGFloat = 32
    static let infoHeight: CGFloat = 32
    static let switchHeight: CGFloat = 48
    static let keySize: CGFloat = 44
    static let shutterSize: CGFloat = 104

    /// 뷰파인더의 자리.
    let photo: CGRect
    let topInfo: CGPoint
    let bottomInfo: CGPoint
    let ratioSwitch: CGPoint
    let grid: CGPoint
    let album: CGPoint
    let version: CGPoint
    /// 임시: 입자와 부드러움 슬라이더. 버튼 줄과 셔터 사이의 한가운데다.
    let texture: CGPoint
    let shutter: CGPoint

    /// `leading`은 다이내믹 아일랜드를 피하는 왼쪽 안전 영역, `aspect`는 사진의 가로÷세로.
    init(size: CGSize, leading: CGFloat, aspect: CGFloat) {
        let top = size.height * Self.margin
        let panel = size.width - Self.panelMargin - Self.panelWidth
        let left = max(leading + 13, 24), right = panel - 24

        // 1.43:1은 위아래 여백까지, 2.39:1은 좌우 폭까지 채운다.
        let height = min(size.height - top * 2, (right - left) / aspect)
        let width = height * aspect
        photo = CGRect(x: (left + right - width) / 2, y: (size.height - height) / 2, width: width, height: height)
        topInfo = CGPoint(x: photo.midX, y: photo.minY - Self.infoHeight / 2)
        bottomInfo = CGPoint(x: photo.midX, y: photo.maxY + Self.infoHeight / 2)

        let center = panel + Self.panelWidth / 2, half = Self.keySize / 2
        let keys = top + Self.switchHeight + 16 + half
        ratioSwitch = CGPoint(x: center, y: top + Self.switchHeight / 2)
        grid = CGPoint(x: panel + half, y: keys)
        album = CGPoint(x: center, y: keys)
        version = CGPoint(x: panel + Self.panelWidth - half, y: keys)
        shutter = CGPoint(x: center, y: size.height - top - Self.shutterSize / 2)
        texture = CGPoint(x: center, y: (keys + half + shutter.y - Self.shutterSize / 2) / 2)
    }
}
