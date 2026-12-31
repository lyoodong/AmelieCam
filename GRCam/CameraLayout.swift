import CoreGraphics

/// 가로 촬영 화면의 배치. 좌표는 가로로 든 화면 전체의 좌상단 기준이다.
/// 앱은 세로 고정이고, CameraScreen이 이 화면을 통째로 돌려서 그린다.
/// 왼쪽에 뷰파인더, 가운데에 인화지와 필름 스위치, 오른쪽에 화각 스위치, 격자와 HDF 버튼, 입자 슬라이더가 있다.
/// 셔터는 오른쪽 아래, 찍은 사진과 카메라 전환 버튼은 셔터의 왼쪽이고 셋의 바닥을 맞춘다.
struct CameraLayout {
    /// 화면 높이에서 위아래 여백 하나가 차지하는 비율. 393pt 화면에서 32pt다.
    private static let margin: CGFloat = 32 / 393
    /// 버튼 묶음의 폭과 화면 오른쪽 끝에서의 거리.
    static let panelWidth: CGFloat = 148
    private static let panelMargin: CGFloat = 32
    /// 인화지와 필름 스위치 줄의 폭과, 버튼 묶음과의 사이.
    static let filmWidth: CGFloat = 121
    private static let filmMargin: CGFloat = 16
    static let infoHeight: CGFloat = 32
    static let switchHeight: CGFloat = 48
    static let keySize: CGFloat = 44
    static let shutterSize: CGFloat = 104

    /// 뷰파인더의 자리.
    let photo: CGRect
    let topInfo: CGPoint
    let bottomInfo: CGPoint
    let focalSwitch: CGPoint
    let grid: CGPoint
    let album: CGPoint
    let flip: CGPoint
    let hdf: CGPoint
    let grain: CGPoint
    let print: CGPoint
    /// 필름 스위치 줄. `Film.allCases`의 순서다.
    let films: [CGPoint]
    /// 임시: RAW와 보통 사진을 비교하는 스위치.
    let source: CGPoint
    let shutter: CGPoint

    /// `leading`은 다이내믹 아일랜드를 피하는 왼쪽 안전 영역, `aspect`는 사진의 가로÷세로.
    init(size: CGSize, leading: CGFloat, aspect: CGFloat) {
        let top = size.height * Self.margin
        let panel = size.width - Self.panelMargin - Self.panelWidth
        let film = panel - Self.filmMargin - Self.filmWidth
        let left = max(leading + 13, 24), right = film - 24

        // 위아래 여백과 좌우 폭 가운데 먼저 닿는 쪽까지 채운다.
        let height = min(size.height - top * 2, (right - left) / aspect)
        let width = height * aspect
        photo = CGRect(x: (left + right - width) / 2, y: (size.height - height) / 2, width: width, height: height)
        topInfo = CGPoint(x: photo.midX, y: photo.minY - Self.infoHeight / 2)
        bottomInfo = CGPoint(x: photo.midX, y: photo.maxY + Self.infoHeight / 2)

        let center = panel + Self.panelWidth / 2, half = Self.keySize / 2
        let keys = top + Self.switchHeight + 16 + half
        focalSwitch = CGPoint(x: center, y: top + Self.switchHeight / 2)
        grid = CGPoint(x: center - Self.panelWidth / 4, y: keys)
        hdf = CGPoint(x: center + Self.panelWidth / 4, y: keys)
        shutter = CGPoint(x: center, y: size.height - top - Self.shutterSize / 2)
        grain = CGPoint(x: center, y: keys + half + 44)
        album = CGPoint(x: film + Self.filmWidth - half, y: size.height - top - half)
        flip = CGPoint(x: film + half, y: album.y)
        print = CGPoint(x: film + Self.filmWidth / 2, y: focalSwitch.y)
        films = Film.allCases.indices.map { CGPoint(x: film + Self.filmWidth / 2, y: keys + CGFloat($0) * (Self.keySize + 8)) }
        source = CGPoint(x: print.x, y: ((films.last?.y ?? keys) + album.y) / 2)
    }
}
