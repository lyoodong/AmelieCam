import AVFoundation
import Photos
import SwiftUI

@MainActor
final class CameraModel: ObservableObject {
    enum Status { case starting, ready, denied, unavailable }

    @Published private(set) var status: Status = .starting
    @Published private(set) var isBusy = false
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var iconAngle: Double = 0
    @Published private(set) var shot = ShotSettings()
    @Published var message: String?

    let preview: PreviewView
    let backdrop = Backdrop()
    private let service = CaptureService()
    private let processor: FilmGradeProcessor
    private let settings = PreviewSettings()
    private let photoQueue = DispatchQueue(label: "camera.photo", qos: .userInitiated)
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var subjectObserver: NSObjectProtocol?
    private var captureAngle: CGFloat = 90
    private var isActive = false

    init() {
        let processor = FilmGradeProcessor()
        let preview = PreviewView()
        self.processor = processor
        self.preview = preview
        let settings = self.settings
        let backdrop = self.backdrop

        // 비디오 큐에서 바로 처리한다. 밀린 프레임은 AVFoundation이 버린다.
        var lastSample = 0.0
        service.onFrame = { [weak preview, weak backdrop] image in
            let shot = settings.get()
            let now = ProcessInfo.processInfo.systemUptime
            // 같은 seed면 입자 무늬가 그대로 멈춰 있다.
            let seed = UInt32(truncatingIfNeeded: Int(now * shot.version.previewGrainRate))
            let samplesBackdrop = now - lastSample >= Backdrop.interval
            if samplesBackdrop { lastSample = now }
            guard let frame = processor.preview(image, shot: shot, seed: seed, samplesBackdrop: samplesBackdrop) else { return }
            DispatchQueue.main.async {
                preview?.show(frame)
                if let colors = frame.backdrop { backdrop?.update(colors) }
            }
        }
        service.onCaptureFinished = { [weak self] in
            DispatchQueue.main.async { self?.isBusy = false }
        }
        let photoQueue = self.photoQueue
        service.onPhoto = { [weak self] result, shot in
            photoQueue.async {
                let outcome = Self.develop(result, shot: shot, processor: processor)
                DispatchQueue.main.async { self?.finish(outcome) }
            }
        }
    }

    // MARK: - 수명 주기

    func activate() async {
        isActive = true
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            status = .denied
            return
        }
        // 권한 창이 떠 있는 동안 백그라운드로 갔을 수 있다.
        guard isActive else { return }
        service.start { [weak self] result in
            DispatchQueue.main.async { self?.cameraChanged(result) }
        }
    }

    func deactivate() {
        isActive = false
        service.stop()
    }

    // MARK: - 조작

    func shoot() {
        guard status == .ready, !isBusy else { return }
        isBusy = true
        service.capture(shot: shot, rotationAngle: captureAngle)
    }

    func select(_ look: Look) {
        shot.look = look
        settings.set(shot: shot)
    }

    func select(_ ratio: FrameRatio) {
        shot.ratio = ratio
        settings.set(shot: shot)
    }

    func select(_ version: LookVersion) {
        shot.version = version
        settings.set(shot: shot)
    }

    /// 초점을 맞췄으면 true.
    func focus(at location: CGPoint) -> Bool {
        guard status == .ready, let point = preview.imagePoint(at: location) else { return false }
        service.focus(at: point)
        return true
    }

    // MARK: - 내부

    private func cameraChanged(_ result: Result<AVCaptureDevice, Error>) {
        guard case .success(let device) = result else {
            status = .unavailable
            return
        }
        status = .ready

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotation = coordinator
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture,
                                                  options: [.initial, .new]) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            DispatchQueue.main.async { self?.rotationChanged(angle) }
        }

        if let subjectObserver { NotificationCenter.default.removeObserver(subjectObserver) }
        subjectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: device, queue: .main
        ) { [service] _ in service.resetFocus() }
    }

    private func rotationChanged(_ angle: CGFloat) {
        captureAngle = angle
        // 화면은 세로 고정이므로 아이콘만 중력 방향으로 돌린다. (270° → -180°)
        iconAngle = Double(90 - angle)
    }

    private func finish(_ outcome: Result<CGImage?, DevelopError>) {
        switch outcome {
        case .success(let image):
            if let image { thumbnail = UIImage(cgImage: image) }
        case .failure(let error):
            message = error.rawValue
        }
    }

    private enum DevelopError: String, Error {
        case capture = "촬영하지 못했습니다. 다시 시도해 주세요."
        case process = "사진을 처리하지 못했습니다."
        case permission = "설정에서 사진 추가 권한을 허용해야 저장할 수 있습니다."
        case save = "사진을 저장하지 못했습니다. 저장 공간을 확인해 주세요."
    }

    /// photoQueue에서 실행: 룩 적용 → 인코딩 → 사진 앱 저장.
    private nonisolated static func develop(_ result: Result<AVCapturePhoto, Error>, shot: ShotSettings,
                                            processor: FilmGradeProcessor) -> Result<CGImage?, DevelopError> {
        guard case .success(let photo) = result else { return .failure(.capture) }
        guard let data = photo.fileDataRepresentation(),
              let output = processor.encodePhoto(data, metadata: photo.metadata, shot: shot) else {
            return .failure(.process)
        }

        let authorized = DispatchSemaphore(value: 0)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in authorized.signal() }
        authorized.wait()
        let authorization = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard authorization == .authorized || authorization == .limited else { return .failure(.permission) }

        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: output.data, options: nil)
            }
            return .success(output.thumbnail)
        } catch {
            return .failure(.save)
        }
    }
}
