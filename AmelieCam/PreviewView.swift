import CoreImage
import MetalKit
import SwiftUI

/// 비디오 큐가 쓰고 메인 스레드가 읽는 최신 프레임 보관함.
/// 그리기가 밀리면 중간 프레임을 버리고 최신 것만 남긴다.
final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CIImage?

    /// 이미 그리기가 예약되어 있으면 false를 반환한다.
    func put(_ newImage: CIImage) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let needsSchedule = image == nil
        image = newImage
        return needsSchedule
    }

    func take() -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        defer { image = nil }
        return image
    }
}

final class PreviewView: MTKView {
    var framing: Framing = .scope
    var sideways = false

    private let processor: FilmGradeProcessor
    private let commandQueue: MTLCommandQueue
    private let frames: FrameBox
    /// 탭 좌표 변환용: 크롭 영역(원본 0~1)과 화면에 그려진 영역(뷰 0~1). 모두 좌상단 원점.
    private var visibleCrop = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var visibleArea = CGRect(x: 0, y: 0, width: 1, height: 1)

    init(device: MTLDevice, processor: FilmGradeProcessor, frames: FrameBox) {
        self.processor = processor
        self.frames = frames
        commandQueue = device.makeCommandQueue()!
        super.init(frame: .zero, device: device)
        framebufferOnly = false // Core Image가 텍스처에 직접 쓴다
        colorPixelFormat = .bgra8Unorm
        isPaused = true
        enableSetNeedsDisplay = false
        backgroundColor = .black
        (layer as? CAMetalLayer)?.colorspace = processor.outputColorSpace
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ rect: CGRect) {
        guard let frame = frames.take(), drawableSize.width > 0, drawableSize.height > 0,
              let drawable = currentDrawable, let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        // 먼저 화면 크기로 줄여 이후 필터가 필요한 픽셀만 처리하게 한다.
        let bounds = CGRect(origin: .zero, size: drawableSize)
        let sourceCrop = framing.cropRect(in: frame.extent, sideways: sideways)
        let fit = min(bounds.width / sourceCrop.width, bounds.height / sourceCrop.height)
        let scaled = frame.transformed(by: CGAffineTransform(scaleX: fit, y: fit))
        let crop = framing.cropRect(in: scaled.extent, sideways: sideways)

        let image = processor.apply(to: scaled)
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: (bounds.midX - crop.midX).rounded(),
                                               y: (bounds.midY - crop.midY).rounded()))
            .composited(over: CIImage(color: .black))
            .cropped(to: bounds)

        let full = scaled.extent
        visibleCrop = CGRect(x: (crop.minX - full.minX) / full.width, y: (full.maxY - crop.maxY) / full.height,
                             width: crop.width / full.width, height: crop.height / full.height)
        visibleArea = CGRect(x: 0.5 - crop.width / bounds.width / 2, y: 0.5 - crop.height / bounds.height / 2,
                             width: crop.width / bounds.width, height: crop.height / bounds.height)

        let destination = CIRenderDestination(width: Int(bounds.width), height: Int(bounds.height),
                                              pixelFormat: colorPixelFormat, commandBuffer: commandBuffer,
                                              mtlTextureProvider: { drawable.texture })
        destination.colorSpace = processor.outputColorSpace
        _ = try? processor.context.startTask(toRender: image, from: bounds, to: destination, at: .zero)

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// 뷰 좌표를 크롭 전 프리뷰 이미지의 0~1 좌표로 바꾼다. 레터박스를 누르면 nil.
    func imagePoint(at location: CGPoint) -> CGPoint? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let point = CGPoint(x: location.x / bounds.width, y: location.y / bounds.height)
        guard visibleArea.contains(point) else { return nil }
        return CGPoint(
            x: visibleCrop.minX + (point.x - visibleArea.minX) / visibleArea.width * visibleCrop.width,
            y: visibleCrop.minY + (point.y - visibleArea.minY) / visibleArea.height * visibleCrop.height)
    }
}

struct PreviewContainer: UIViewRepresentable {
    let view: PreviewView
    func makeUIView(context: Context) -> PreviewView { view }
    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
