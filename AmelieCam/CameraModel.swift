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
    @Published private(set) var shot: ShotSettings
    /// 이 앱으로 찍은 사진. 최신순.
    @Published private(set) var photos = PhotoStore.all()
    @Published var message: String?

    /// 버전이 늘어나면 키가 바뀌어 새 버전부터 보여 준다.
    private static let versionKey = "versionOf\(Film.luts.count)"
    private static let motionKey = "shotMotion"
    private nonisolated static let thumbnailEdge = 320

    let preview: PreviewView
    let backdrop = Backdrop()
    let drops = PhotoDrops()
    let film = FilmRolls()
    private let service = CaptureService()
    private let processor: FilmGradeProcessor
    private let previewRatio: PreviewRatio
    private let photoQueue = DispatchQueue(label: "camera.photo", qos: .userInitiated)
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var subjectObserver: NSObjectProtocol?
    private var captureAngle: CGFloat = 0
    private var isActive = false

    init() {
        let processor = FilmGradeProcessor()
        let preview = PreviewView()
        self.processor = processor
        self.preview = preview
        var shot = ShotSettings()
        if let saved = UserDefaults.standard.object(forKey: Self.versionKey) as? Int, Film.luts.indices.contains(saved) {
            shot.version = saved
        }
        if let saved = UserDefaults.standard.string(forKey: Self.motionKey), let motion = ShotMotion(rawValue: saved) {
            shot.motion = motion
        }
        self.shot = shot
        let previewRatio = PreviewRatio(shot.ratio)
        self.previewRatio = previewRatio
        let backdrop = self.backdrop

        // 비디오 큐에서 바로 처리한다. 밀린 프레임은 AVFoundation이 버린다. 필터는 촬영한 사진에만 입힌다.
        var lastSample = 0.0
        service.onFrame = { [weak preview, weak backdrop] image in
            let now = ProcessInfo.processInfo.systemUptime
            let samplesBackdrop = now - lastSample >= Backdrop.interval
            if samplesBackdrop { lastSample = now }
            guard let frame = processor.preview(image, ratio: previewRatio.get(),
                                                samplesBackdrop: samplesBackdrop) else { return }
            DispatchQueue.main.async {
                preview?.show(frame)
                if let color = frame.backdrop { backdrop?.update(color) }
            }
        }
        service.onCaptureFinished = { [weak self] in
            DispatchQueue.main.async { self?.isBusy = false }
        }
        let photoQueue = self.photoQueue
        service.onPhoto = { [weak self] result, shot in
            let id = UUID()
            var still: CGImage?
            if case .success = result { still = shot.still }
            // 필름은 앞 사진의 처리를 기다리지 않고 찍자마자 감는다.
            if shot.motion == .wind, let still {
                DispatchQueue.main.async { self?.wind(id, still: still, angle: shot.angle) }
            }
            photoQueue.async { [still] in
                if shot.motion == .drop, let still, let images = DropImages(still: still) {
                    DispatchQueue.main.async { self?.hang(id, images: images) }
                }
                let outcome = Self.develop(result, shot: shot, processor: processor)
                let thumbnail = (try? outcome.get()).flatMap { PhotoStore.image(for: $0, longEdge: Self.thumbnailEdge) }
                let film = shot.motion == .drop ? thumbnail?.cgImage.flatMap { DropImages.film($0, turned: shot.angle) } : nil
                DispatchQueue.main.async {
                    self?.finish(outcome, id: id, motion: shot.motion, thumbnail: thumbnail, film: film)
                }
            }
        }
        refreshThumbnail()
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
        var taken = shot
        taken.still = preview.image
        taken.angle = iconAngle
        service.capture(taken, rotationAngle: captureAngle)
    }

    func select(_ ratio: FrameRatio) {
        shot.ratio = ratio
        previewRatio.set(ratio)
    }

    func select(version: Int) {
        shot.version = version
        UserDefaults.standard.set(version, forKey: Self.versionKey)
    }

    /// 이미 찍은 사진은 찍을 때 고른 동작을 끝까지 따른다.
    func switchMotion() {
        shot.motion = shot.motion.other
        UserDefaults.standard.set(shot.motion.rawValue, forKey: Self.motionKey)
    }

    /// 앱 안의 사본만 지운다. 사진 앱에 저장된 사진은 그대로 둔다.
    func remove(_ photo: SavedPhoto) -> Bool {
        guard (try? PhotoStore.remove(photo)) != nil else { return false }
        photos.removeAll { $0 == photo }
        refreshThumbnail()
        return true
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
        // 화면은 가로 고정이므로 아이콘만 중력 방향으로 돌린다. (270° → 90°)
        iconAngle = Double(angle > 180 ? 360 - angle : -angle)
    }

    private func hang(_ id: UUID, images: DropImages) {
        if !UIAccessibility.isReduceMotionEnabled { drops.hang(id, images: images) }
    }

    private func wind(_ id: UUID, still: CGImage, angle: Double) {
        if !UIAccessibility.isReduceMotionEnabled { film.wind(id, still: still, angle: angle) }
    }

    /// 목록에는 바로 넣고, 버튼의 사진은 물방울이 닿거나 필름 색이 다 입혀질 때 바꾼다.
    private func finish(_ outcome: Result<SavedPhoto, DevelopError>, id: UUID, motion: ShotMotion,
                        thumbnail: UIImage?, film pixels: Pixels?) {
        switch outcome {
        case .success(let photo):
            photos.insert(photo, at: 0)
            let land: () -> Void = { [weak self] in
                guard let self, self.photos.contains(photo) else { return } // 그사이 지웠을 수 있다
                self.thumbnail = thumbnail
            }
            switch motion {
            case .drop: drops.release(id, film: pixels, land: land)
            case .wind: film.finish(id, film: thumbnail, land: land)
            }
        case .failure(let error):
            drops.cancel(id)
            film.cancel(id)
            message = error.rawValue
        }
    }

    private func refreshThumbnail() {
        guard let latest = photos.first else {
            thumbnail = nil
            return
        }
        Task {
            let image = await Task.detached { PhotoStore.image(for: latest, longEdge: Self.thumbnailEdge) }.value
            if photos.first == latest { thumbnail = image }
        }
    }

    private enum DevelopError: String, Error {
        case capture = "촬영하지 못했습니다. 다시 시도해 주세요."
        case process = "사진을 처리하지 못했습니다."
        case permission = "설정에서 사진 추가 권한을 허용해야 저장할 수 있습니다."
        case save = "사진을 저장하지 못했습니다. 저장 공간을 확인해 주세요."
        case album = "사진 앱에는 저장했지만 앱 안의 목록에는 넣지 못했습니다."
    }

    /// photoQueue에서 실행: 룩 적용 → 인코딩 → 사진 앱 저장 → 앱 안 목록에 추가.
    private nonisolated static func develop(_ result: Result<AVCapturePhoto, Error>, shot: ShotSettings,
                                            processor: FilmGradeProcessor) -> Result<SavedPhoto, DevelopError> {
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
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: output, options: nil)
            }
        } catch {
            return .failure(.save)
        }
        guard let saved = try? PhotoStore.add(output) else { return .failure(.album) }
        return .success(saved)
    }
}
