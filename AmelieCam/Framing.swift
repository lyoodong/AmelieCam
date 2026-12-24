import CoreGraphics

enum Framing: String {
    case scope = "2.39:1"
    case full = "4:3"

    var next: Framing { self == .scope ? .full : .scope }

    /// 결과물 영역. `sideways`는 폰을 가로로 든 상태의 세로 프리뷰처럼
    /// 화면의 "가로"가 이미지의 세로축에 놓인 경우를 뜻한다.
    func cropRect(in extent: CGRect, sideways: Bool = false) -> CGRect {
        guard self == .scope else { return extent }
        let ratio: CGFloat = 2.39
        if sideways {
            let width = min(extent.width, extent.height / ratio)
            return CGRect(x: extent.midX - width / 2, y: extent.minY, width: width, height: extent.height).integral
        }
        let height = min(extent.height, extent.width / ratio)
        return CGRect(x: extent.minX, y: extent.midY - height / 2, width: extent.width, height: height).integral
    }
}
