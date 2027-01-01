import AVFoundation
import os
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
    /// 길게 눌러 초점과 노출을 고정했으면 true. 화면을 다시 누르면 풀린다.
    @Published private(set) var isLocked = false
    /// 렌즈를 닦으라는 알림을 띄우는 동안 true.
    @Published private(set) var showsSmudge = false
    private var isSmudged = false

    private static let focalKey = "focalLength"
    private static let hdfKey = "usesHDF"
    private static let grainKey = "grain"
    private static let filmKey = "film"
    private static let versionsKey = "filmVersions"
    private static let printKey = "usesPrint"
    private nonisolated static let thumbnailEdge = 320

    let preview: PreviewView
    let backdrop = Backdrop()
    let info = ShotInfo()
    private let service = CaptureService()
    private let developer: PhotoDeveloper
    private let previewFocal: PreviewFocal
    private let photoQueue = DispatchQueue(label: "camera.photo", qos: .userInitiated)
    private var device: AVCaptureDevice?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var subjectObserver: NSObjectProtocol?
    /// 카메라 화면을 가로로 바로 세우는 각도. 0(다이내믹 아일랜드가 왼쪽) 아니면 180이다. 세로는 현상할 때 세운다.
    private var captureAngle: CGFloat = 0
    private var uprightTurns = 0
    private var isActive = false

    init() {
        let developer = PhotoDeveloper()
        let preview = PreviewView()
        self.developer = developer
        self.preview = preview
        var shot = ShotSettings()
        if let saved = FocalLength(rawValue: UserDefaults.standard.integer(forKey: Self.focalKey)) { shot.focal = saved }
        shot.usesHDF = UserDefaults.standard.object(forKey: Self.hdfKey) as? Bool ?? true
        if let saved = UserDefaults.standard.object(forKey: Self.grainKey) as? Int, ShotSettings.grainRange.contains(saved) {
            shot.grain = saved
        }
        shot.film = UserDefaults.standard.string(forKey: Self.filmKey).flatMap(Film.init)
        for (key, version) in UserDefaults.standard.dictionary(forKey: Self.versionsKey) as? [String: Int] ?? [:] {
            if let film = Film(rawValue: key), (0..<film.versionCount).contains(version) { shot.versions[film] = version }
        }
        shot.usesPrint = UserDefaults.standard.bool(forKey: Self.printKey)
        self.shot = shot
        developer.showLook(of: shot)
        // 아이폰은 앱 빌드나 iOS가 바뀌면 모델을 다시 준비한다. 그때만 스플래시를 띄운다.
        isPreparing = developer.needsSplash
        let previewFocal = PreviewFocal(shot.focal)
        self.previewFocal = previewFocal
        let backdrop = self.backdrop

        // 비디오 큐에서 바로 처리한다. 밀린 프레임은 AVFoundation이 버린다.
        var lastSample = 0.0
        service.onFrame = { [weak self, weak preview, weak backdrop] image, equivalent in
            let now = ProcessInfo.processInfo.systemUptime
            let samplesBackdrop = now - lastSample >= Backdrop.interval
            if samplesBackdrop { lastSample = now }
            guard let frame = developer.preview(image, equivalent: equivalent, focal: previewFocal.get(),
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
                let outcome = Self.develop(result, info: info, developer: developer)
                let thumbnail = (try? outcome.get()).flatMap { PhotoStore.image(for: $0, longEdge: Self.thumbnailEdge) }
                DispatchQueue.main.async { self?.finish(outcome, thumbnail: thumbnail) }
            }
        }
        developer.whenSettled { [weak self] in self?.isPreparing = false }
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
        startCamera()
    }

    private func startCamera() {
        service.start(isSelfie: shot.isSelfie, focal: shot.focal) { [weak self] result in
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
        if developing == 0 { DevelopStep.enter(.capture) }
        developing += 1
        var shot = self.shot
        shot.viewLight = developer.viewLight
        service.capture(shot, rotationAngle: captureAngle, uprightTurns: uprightTurns)
        reportIfStuck()
    }

    /// 임시: 30초 동안 한 장도 끝나지 않으면 멈춘 단계를 알린다.
    private func reportIfStuck() {
        let before = finished
        Task {
            try? await Task.sleep(for: .seconds(30))
            guard developing > 0, finished == before else { return }
            message = "사진 처리가 30초 넘게 끝나지 않았습니다.\n멈춘 단계: \(DevelopStep.current.rawValue)"
        }
    }

    func select(_ focal: FocalLength) {
        show(focal)
        service.show(focal)
        if !shot.isSelfie { UserDefaults.standard.set(focal.rawValue, forKey: Self.focalKey) }
    }

    private func show(_ focal: FocalLength) {
        shot.focal = focal
        previewFocal.set(focal)
    }

    /// 뒷면 카메라와 셀카를 오간다. 셀카는 팔 길이에서 찍으므로 넓은 28mm로 시작하고, 돌아오면 쓰던 화각으로 되돌린다.
    func flipCamera() {
        guard status == .ready, !isBusy else { return }
        status = .starting
        shot.isSelfie.toggle()
        isLocked = false // 다른 카메라에는 고정한 값을 옮길 수 없다
        show(shot.isSelfie ? .mm28 : FocalLength(rawValue: UserDefaults.standard.integer(forKey: Self.focalKey)) ?? .mm40)
        startCamera()
    }

    /// 임시: RAW와 아이폰이 처리한 보통 사진을 비교한다.
    func toggleRAW() { shot.usesRAW.toggle() }

    func toggleHDF() {
        shot.usesHDF.toggle()
        UserDefaults.standard.set(shot.usesHDF, forKey: Self.hdfKey)
    }

    func select(grain: Int) {
        guard grain != shot.grain else { return }
        shot.grain = grain
        UserDefaults.standard.set(grain, forKey: Self.grainKey)
    }

    /// 켜진 필름이면 끄고, 아니면 그 필름으로 바꾼다. 한 번에 하나만 입힌다.
    func toggle(_ film: Film) {
        shot.film = shot.film == film ? nil : film
        lookChanged()
    }

    /// 버전을 고르면 그 필름을 켠다.
    func select(version: Int, of film: Film) {
        shot.versions[film] = version
        shot.film = film
        lookChanged()
    }

    func togglePrint() {
        shot.usesPrint.toggle()
        lookChanged()
    }

    private func lookChanged() {
        developer.showLook(of: shot)
        let versions = shot.versions.map { ($0.key.rawValue, $0.value) }
        UserDefaults.standard.set(shot.film?.rawValue, forKey: Self.filmKey)
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: versions), forKey: Self.versionsKey)
        UserDefaults.standard.set(shot.usesPrint, forKey: Self.printKey)
    }

    /// 앱 안의 사본만 지운다. 사진 앱에 저장된 사진은 그대로 둔다.
    func remove(_ photo: SavedPhoto) -> Bool {
        guard (try? PhotoStore.remove(photo)) != nil else { return false }
        photos.removeAll { $0 == photo }
        refreshThumbnail()
        return true
    }

    /// 누른 물체에 초점을 맞춘다. 길게 누르면(`locks`) 초점과 노출을 고정하고, 고정한 뒤에 짧게 누르면 풀고 자동으로 돌아간다.
    /// 초점을 맞췄으면 true.
    func focus(at location: CGPoint, locks: Bool) -> Bool {
        guard status == .ready else { return false }
        if isLocked, !locks {
            isLocked = false
            service.unlock()
            return false
        }
        guard let point = preview.imagePoint(at: location) else { return false }
        isLocked = locks
        service.focus(at: point, locks: locks)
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
        ) { [service] _ in service.sceneChanged() }
    }

    /// 배경색을 뽑을 때마다 촬영 정보도 새로 읽는다. 카메라가 쉬는 동안에는 읽지 않는다.
    private func updateInfo() {
        guard let device else { return }
        info.update(from: device)
        checkLens(of: device)
    }

    /// 렌즈에 얼룩이 생기면 한 번만 잠깐 알린다. 닦은 뒤에 또 묻으면 다시 알린다.
    private func checkLens(of device: AVCaptureDevice) {
        guard let found = device.isLensSmudged, found != isSmudged else { return }
        isSmudged = found
        showsSmudge = found
        guard found else { return }
        Task {
            try? await Task.sleep(for: .seconds(4))
            showsSmudge = false
        }
    }

    private func rotationChanged(_ angle: CGFloat) {
        // 센서는 가로이므로 가로로 먼저 바로 세우고, 세로로 들었으면 현상할 때 마저 돌린다.
        captureAngle = angle == 180 ? 180 : 0
        uprightTurns = (Int((angle - captureAngle) / 90) % 4 + 4) % 4
        service.turn((Int(angle / 90) % 4 + 4) % 4)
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

    /// photoQueue에서 실행: 룩 적용 → 인코딩 → 사진 앱 저장과 앱 안 목록에 추가(함께).
    private nonisolated static func develop(_ result: Result<AVCapturePhoto, Error>, info: CaptureInfo,
                                            developer: PhotoDeveloper) -> Result<SavedPhoto, DevelopError> {
        defer { DevelopStep.enter(.rest) }
        guard case .success(let photo) = result else { return .failure(.capture) }
        guard let data = photo.fileDataRepresentation(),
              let output = developer.encodePhoto(data, isRAW: photo.isRawPhoto, metadata: photo.metadata, info: info) else {
            return .failure(.process)
        }

        DevelopStep.enter(.save)
        let authorized = DispatchSemaphore(value: 0)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in authorized.signal() }
        authorized.wait()
        let authorization = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard authorization == .authorized || authorization == .limited else { return .failure(.permission) }

        // 사진 앱이 저장하는 동안 앱 안에서 볼 사본도 만든다.
        let copy = OSAllocatedUnfairLock<SavedPhoto?>(initialState: nil), copying = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: copying) {
            let added = try? PhotoStore.add(output)
            copy.withLock { $0 = added }
        }
        let isSaved = (try? PHPhotoLibrary.shared().performChangesAndWait {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: output, options: nil)
        }) != nil
        copying.wait()
        let added = copy.withLock { $0 }
        guard isSaved else {
            if let added { try? PhotoStore.remove(added) } // 사진 앱에 없는 사진이 목록에 남지 않게 한다
            return .failure(.save)
        }
        return added.map { .success($0) } ?? .failure(.album)
    }
}
