import AVFoundation
import Photos
import SwiftUI

@MainActor
final class CameraModel: ObservableObject {
    enum Status { case starting, ready, denied, unavailable }

    @Published private(set) var status: Status = .starting
    /// 새로 깔거나 업데이트한 뒤 첫 실행에서 거리 모델을 준비하는 동안 true. 스플래시를 띄운다.
    @Published private(set) var isPreparing: Bool
    @Published private(set) var isBusy = false
    /// 찍었지만 아직 처리가 끝나지 않은 사진 수.
    @Published private var developing = 0
    var isDeveloping: Bool { developing > 0 }
    /// 지금까지 처리를 마친 사진 수. 실패한 것도 센다.
    private var finished = 0
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var shot: ShotSettings
    /// 이 앱으로 찍은 사진. 최신순.
    @Published private(set) var photos = PhotoStore.all()
    @Published var message: String?

    /// 버전이 늘어나면 키가 바뀌어 새 버전부터 보여 준다.
    private static let versionKey = "versionOf\(Film.luts.count)"
    private static let lutKey = "usesLUT"
    private static let blurKey = "blursBackground"
    private static let rawKey = "usesRAW"
    private static let softnessKey = "softness"
    private static let grainKey = "grain"
    private static let preparedKey = "preparedFor"
    private nonisolated static let thumbnailEdge = 320

    let preview: PreviewView
    let backdrop = Backdrop()
    let info = ShotInfo()
    private let service = CaptureService()
    private let processor: FilmGradeProcessor
    private let previewRatio: PreviewRatio
    private let photoQueue = DispatchQueue(label: "camera.photo", qos: .userInitiated)
    private var device: AVCaptureDevice?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var subjectObserver: NSObjectProtocol?
    /// 사진은 늘 가로로 저장하므로 0(다이내믹 아일랜드가 왼쪽) 아니면 180이다.
    private var captureAngle: CGFloat = 0
    private var uprightTurns = 0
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
        shot.usesLUT = UserDefaults.standard.object(forKey: Self.lutKey) as? Bool ?? true
        shot.blursBackground = UserDefaults.standard.object(forKey: Self.blurKey) as? Bool ?? true
        shot.usesRAW = UserDefaults.standard.object(forKey: Self.rawKey) as? Bool ?? true
        if let saved = UserDefaults.standard.object(forKey: Self.softnessKey) as? Int, ShotSettings.softnessRange.contains(saved) {
            shot.softness = saved
        }
        if let saved = UserDefaults.standard.object(forKey: Self.grainKey) as? Int, ShotSettings.grainRange.contains(saved) {
            shot.grain = saved
        }
        self.shot = shot
        // 아이폰은 앱 빌드나 iOS가 바뀌면 모델을 다시 준비한다. 그때만 스플래시를 띄운다.
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let environment = "\(build), iOS \(UIDevice.current.systemVersion)"
        isPreparing = UserDefaults.standard.string(forKey: Self.preparedKey) != environment
        let previewRatio = PreviewRatio(shot.ratio)
        self.previewRatio = previewRatio
        let backdrop = self.backdrop

        // 비디오 큐에서 바로 처리한다. 밀린 프레임은 AVFoundation이 버린다. 필터는 촬영한 사진에만 입힌다.
        var lastSample = 0.0
        service.onFrame = { [weak self, weak preview, weak backdrop] image, field in
            let now = ProcessInfo.processInfo.systemUptime
            let samplesBackdrop = now - lastSample >= Backdrop.interval
            if samplesBackdrop { lastSample = now }
            guard let frame = processor.preview(image, field: field, ratio: previewRatio.get(),
                                                samplesBackdrop: samplesBackdrop) else { return }
            DispatchQueue.main.async {
                preview?.show(frame)
                if let color = frame.backdrop {
                    backdrop?.update(color)
                    self?.updateInfo()
                }
            }
        }
        service.onCaptureFinished = { [weak self] in
            DispatchQueue.main.async { self?.isBusy = false }
        }
        let photoQueue = self.photoQueue
        service.onPhoto = { [weak self] result, info in
            photoQueue.async {
                let outcome = Self.develop(result, info: info, processor: processor)
                let thumbnail = (try? outcome.get()).flatMap { PhotoStore.image(for: $0, longEdge: Self.thumbnailEdge) }
                DispatchQueue.main.async { self?.finish(outcome, thumbnail: thumbnail) }
            }
        }
        processor.whenPrepared { [weak self] isPrepared in
            self?.isPreparing = false
            if isPrepared { UserDefaults.standard.set(environment, forKey: Self.preparedKey) }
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
        if developing == 0 { DevelopStep.enter("촬영") }
        developing += 1
        service.capture(shot, rotationAngle: captureAngle, uprightTurns: uprightTurns)
        reportIfStuck()
    }

    /// 임시: 30초 동안 한 장도 끝나지 않으면 멈춘 단계를 알린다.
    private func reportIfStuck() {
        let before = finished
        Task {
            try? await Task.sleep(for: .seconds(30))
            guard developing > 0, finished == before else { return }
            message = "사진 처리가 30초 넘게 끝나지 않았습니다.\n멈춘 단계: \(DevelopStep.name)"
        }
    }

    func select(_ ratio: FrameRatio) {
        shot.ratio = ratio
        previewRatio.set(ratio)
    }

    func select(version: Int) {
        shot.version = version
        UserDefaults.standard.set(version, forKey: Self.versionKey)
        if !shot.usesLUT { toggleLUT() } // 버전을 고르면 그 LUT를 쓰겠다는 뜻이다
    }

    func toggleLUT() {
        shot.usesLUT.toggle()
        UserDefaults.standard.set(shot.usesLUT, forKey: Self.lutKey)
    }

    func toggleBlur() {
        shot.blursBackground.toggle()
        UserDefaults.standard.set(shot.blursBackground, forKey: Self.blurKey)
    }

    func toggleRAW() {
        shot.usesRAW.toggle()
        UserDefaults.standard.set(shot.usesRAW, forKey: Self.rawKey)
    }

    func select(softness: Int) {
        guard softness != shot.softness else { return }
        shot.softness = softness
        UserDefaults.standard.set(softness, forKey: Self.softnessKey)
    }

    func select(grain: Int) {
        guard grain != shot.grain else { return }
        shot.grain = grain
        UserDefaults.standard.set(grain, forKey: Self.grainKey)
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
        shot.focus = point
        return true
    }

    // MARK: - 내부

    private func cameraChanged(_ result: Result<AVCaptureDevice, Error>) {
        guard case .success(let device) = result else {
            status = .unavailable
            return
        }
        status = .ready
        self.device = device
        info.start()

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
        ) { [weak self, service] _ in
            service.resetFocus()
            DispatchQueue.main.async { self?.shot.focus = nil }
        }
    }

    /// 배경색을 뽑을 때마다 촬영 정보도 새로 읽는다. 카메라가 쉬는 동안에는 읽지 않는다.
    private func updateInfo() {
        if let device { info.update(from: device) }
    }

    private func rotationChanged(_ angle: CGFloat) {
        // 세로로 들고 찍어도 뷰파인더에 보이는 그대로 가로로 둔다. 반대로 뒤집어 든 가로만 바로 세운다.
        captureAngle = angle == 180 ? 180 : 0
        uprightTurns = (Int((angle - captureAngle) / 90) % 4 + 4) % 4
    }

    private func finish(_ outcome: Result<SavedPhoto, DevelopError>, thumbnail: UIImage?) {
        developing -= 1
        finished += 1
        switch outcome {
        case .success(let photo):
            photos.insert(photo, at: 0)
            self.thumbnail = thumbnail
        case .failure(let error):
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
    private nonisolated static func develop(_ result: Result<AVCapturePhoto, Error>, info: CaptureInfo,
                                            processor: FilmGradeProcessor) -> Result<SavedPhoto, DevelopError> {
        guard case .success(let photo) = result else { return .failure(.capture) }
        guard let data = photo.fileDataRepresentation(),
              let output = processor.encodePhoto(data, isRAW: photo.isRawPhoto, metadata: photo.metadata, info: info) else {
            return .failure(.process)
        }

        DevelopStep.enter("사진 저장 권한 확인")
        let authorized = DispatchSemaphore(value: 0)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in authorized.signal() }
        authorized.wait()
        let authorization = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard authorization == .authorized || authorization == .limited else { return .failure(.permission) }

        DevelopStep.enter("사진 앱에 저장")
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: output, options: nil)
            }
        } catch {
            return .failure(.save)
        }
        DevelopStep.enter("앱 안에 저장")
        guard let saved = try? PhotoStore.add(output) else { return .failure(.album) }
        return .success(saved)
    }
}
