import SwiftUI
import UIKit

/// 메인 스레드가 바꾸고 비디오 큐가 읽는 프리뷰 설정.
final class PreviewSettings: @unchecked Sendable {
    private let lock = NSLock()
    private var framing: Framing = .scope
    private var sideways = false

    func set(framing: Framing) {
        lock.lock()
        defer { lock.unlock() }
        self.framing = framing
    }

    func set(sideways: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.sideways = sideways
    }

    func get() -> (framing: Framing, sideways: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (framing, sideways)
    }
}

final class PreviewView: UIView {
    private var current: FilmGradeProcessor.Preview?

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        layer.contentsGravity = .resizeAspect // 남는 영역이 레터박스가 된다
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

    /// 뷰 좌표를 크롭 전 프리뷰 이미지의 0~1 좌표로 바꾼다. 레터박스를 누르면 nil.
    func imagePoint(at location: CGPoint) -> CGPoint? {
        guard let current, bounds.width > 0, bounds.height > 0 else { return nil }
        let width = CGFloat(current.image.width), height = CGFloat(current.image.height)
        let fit = min(bounds.width / width, bounds.height / height)
        let area = CGRect(x: bounds.midX - width * fit / 2, y: bounds.midY - height * fit / 2,
                          width: width * fit, height: height * fit)
        guard area.contains(location) else { return nil }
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
