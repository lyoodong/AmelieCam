import SwiftUI
import UIKit

/// 메인 스레드가 바꾸고 비디오 큐가 읽는 프리뷰 비율.
final class PreviewRatio: @unchecked Sendable {
    private let lock = NSLock()
    private var ratio: FrameRatio

    init(_ ratio: FrameRatio) { self.ratio = ratio }

    func set(_ ratio: FrameRatio) {
        lock.lock()
        defer { lock.unlock() }
        self.ratio = ratio
    }

    func get() -> FrameRatio {
        lock.lock()
        defer { lock.unlock() }
        return ratio
    }
}

final class PreviewView: UIView {
    private var current: FilmGradeProcessor.Preview?
    /// 지금 보이는 화면.
    var image: CGImage? { current?.image }

    init() {
        super.init(frame: .zero)
        // 비율을 바꾸는 동안에도 틈이 보이지 않게 채운다. 평소에는 뷰와 이미지의 비율이 같다.
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ preview: FilmGradeProcessor.Preview) {
        current = preview
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = preview.image
        CATransaction.commit()
    }

    /// 뷰 좌표를 크롭 전 프리뷰 이미지의 0~1 좌표로 바꾼다. 아직 이미지가 없으면 nil.
    func imagePoint(at location: CGPoint) -> CGPoint? {
        guard let current, bounds.width > 0, bounds.height > 0 else { return nil }
        let width = CGFloat(current.image.width), height = CGFloat(current.image.height)
        let scale = max(bounds.width / width, bounds.height / height)
        let area = CGRect(x: bounds.midX - width * scale / 2, y: bounds.midY - height * scale / 2,
                          width: width * scale, height: height * scale)
        let crop = current.visibleCrop
        return CGPoint(x: crop.minX + (location.x - area.minX) / area.width * crop.width,
                       y: crop.minY + (location.y - area.minY) / area.height * crop.height)
    }
}

struct PreviewContainer: UIViewRepresentable {
    let view: PreviewView
    func makeUIView(context: Context) -> PreviewView { view }
    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
