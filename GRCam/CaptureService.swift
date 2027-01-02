import AudioToolbox
import AVFoundation
import CoreImage

/// 초점을 정한 방법. 값은 EXIF에 남긴다.
enum FocusSource: Int {
    /// 장면의 주된 물체. 셀카에서는 얼굴이다.
    case auto
    /// 누른 물체를 놓쳐서 마지막으로 본 자리.
    case lost
    /// 누른 물체를 따라감.
    case following
    /// 길게 눌러 고정함.
    case locked
}

/// 찍는 순간의 설정과 카메라 상태.
struct CaptureInfo {
    var shot = ShotSettings()
    /// 카메라 화면을 바로 세우려고 돌린 각도. 0 아니면 180.
    var angle: CGFloat = 0
    /// 저장하는 사진 속 장면을 똑바로 세우려면 시계 방향으로 90도씩 몇 번 돌려야 하는지. 세로로 들고 찍으면 1이나 3이다.
    var uprightTurns = 0
    /// 카메라 화면 전체의 35mm 환산 화각(mm).
    var equivalent: CGFloat = 24
    /// 찍는 순간의 렌즈 위치. 0이 가장 가까운 초점이다.
    var lensPosition: Float = 0
    /// 렌즈가 초점을 맞춘 거리(m)의 역수. 멀수록 0에 가깝다.
    var diopters: Float = 0
    /// 셔터를 누른 때. 기기가 켜진 뒤의 시간(초)이다.
    var pressedAt = ProcessInfo.processInfo.systemUptime
    /// 셔터를 누르고 초점이 잡힐 때까지 기다린 시간(초).
    var focusWait = 0.0
    /// 임시: 셔터를 누르고 카메라에 사진을 맡길 때, 센서가 빛을 받기 시작할 때와 마칠 때까지 걸린 시간(초). 예: "call 0.01 open 0.05 close 0.10 "
    var moments = ""
    /// 셔터를 누르고 아이폰이 사진을 넘겨줄 때까지 걸린 시간(초).
    var captureTime = 0.0
    /// 초점을 맞춘 곳. 센서 전체 기준 0~1 좌표다.
    var focus = CGPoint(x: 0.5, y: 0.5)
    var focusSource = FocusSource.auto
    /// 렌즈에 얼룩이 있으면 1, 없으면 0, 아이폰이 아직 모르거나 알려 주지 않으면 -1.
    var smudge = -1
    /// 찍는 순간의 촬영 화면에서 미리 구한 거리.
    var depth: DepthAhead.Shot?

    /// 사진의 화각과 든 방향.
    var framing: Framing { Framing(focal: shot.focal, isSelfie: shot.isSelfie, turns: (Int(angle / 90) + uprightTurns) % 4) }

    mutating func mark(_ moment: String) {
        moments += String(format: "\(moment) %.2f ", ProcessInfo.processInfo.systemUptime - pressedAt)
    }
}

extension AVCaptureDevice {
    /// 렌즈에 얼룩이 있는지. 아직 모르거나 iOS 26보다 낮으면 nil.
    var isLensSmudged: Bool? {
        guard #available(iOS 26.0, *) else { return nil }
        switch cameraLensSmudgeDetectionStatus {
        case .smudged: return true
        case .smudgeNotDetected: return false
        default: return nil
        }
    }
}

/// AVCaptureSession 담당. 세션 관련 작업은 모두 sessionQueue에서 수행한다.
final class CaptureService: NSObject, @unchecked Sendable {
    enum CaptureError: Error { case cameraUnavailable }

    /// 카메라 화면과, 화면 전체의 35mm 환산 화각(mm).
    var onFrame: ((CIImage, CGFloat) -> Void)?
    /// 카메라에 사진을 맡기기 바로 전에 부른다.
    var onShoot: (() -> DepthAhead.Shot)?
    var onPhoto: ((Result<AVCapturePhoto, Error>, CaptureInfo) -> Void)?
    var onCaptureFinished: (() -> Void)?

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let videoQueue = DispatchQueue(label: "camera.video", qos: .userInteractive)
    private var input: AVCaptureDeviceInput?
    private var pending = CaptureInfo()
    /// 카메라를 바꿀 때 videoQueue에서 바꾼다. sessionQueue는 그대로 읽어도 된다.
    private var equivalent: CGFloat = 24
    /// 이번 촬영의 결과를 넘겼으면 true.
    private var isDelivered = false

    /// 렌즈가 보는 영역의 폭. 카메라 화면 전체에 대한 비율이다. 기본값(약 0.18)은 넓어서 옆의 다른 물체를 잡는다.
    private static let focusWidth: CGFloat = 0.08
    /// 셔터를 누른 뒤 초점이 잡히기를 기다리는 가장 긴 시간(초). 어두워서 못 잡아도 그 뒤에는 찍는다.
    private static let focusPatience = 1.0
    /// 렌즈에 새 초점을 맡긴 뒤 움직이기 시작할 때까지의 여유(초).
    private static let focusDelay = 0.3
    private static let center = CGPoint(x: 0.5, y: 0.5)
    /// 렌즈가 보는 곳. 센서 기준 0~1 좌표다.
    private var focusPoint = center
    private var focusSource = FocusSource.auto
    /// 눌러서 고른 물체가 지금 있는 곳. 센서 기준이고, 누르지 않았거나 사진 밖으로 나갔으면 nil.
    private var subject: CGPoint?
    private let tracker = SubjectTracker()
    /// 초점을 새로 정할 때마다 바뀐다. 전에 맡긴 일의 소식을 걸러 낸다.
    private var focusID = 0
    /// 길게 눌러 고정한 렌즈 위치와 노출. 앨범에 다녀오면 다시 맞춘다.
    private var held: (lens: Float, duration: CMTime, iso: Float)?
    private var focal = FocalLength.mm40
    /// 렌즈에 마지막으로 초점을 맡긴 때.
    private var focusedAt = DispatchTime.now()
    /// 셔터를 누른 뒤부터 촬영이 끝날 때까지 true. 그동안 들어온 초점 요청은 끝난 뒤에 처리한다.
    private var isCapturing = false
    private var postponedFocus: (() -> Void)?

    /// 앞면이나 뒷면 카메라를 켠다. 다른 쪽이 켜져 있으면 바꾼다.
    func start(isSelfie: Bool, focal: FocalLength, completion: @escaping (Result<AVCaptureDevice, Error>) -> Void) {
        sessionQueue.async { [self] in
            do {
                let position: AVCaptureDevice.Position = isSelfie ? .front : .back
                let isNew = input?.device.position != position
                if isNew { try configure(position) }
                self.focal = focal
                tracker.look(within: area)
                // RAW에 쓸 메모리를 미리 잡아 둔다. 그러지 않으면 셔터를 누른 뒤에 잡느라 늦어질 수 있다.
                if isNew { photoOutput.setPreparedPhotoSettingsArray([makeSettings(usesRAW: true)], completionHandler: nil) }
                if isNew || !session.isRunning {
                    if !session.isRunning { session.startRunning() }
                    startFocus(isNewCamera: isNew)
                }
                completion(.success(input!.device))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            tracker.stop()
            if focusSource == .locked, held == nil { holdLens() } // 고정하자마자 떠났다
            if session.isRunning { session.stopRunning() }
        }
    }

    func capture(_ shot: ShotSettings, rotationAngle: CGFloat, uprightTurns: Int) {
        let pressedAt = ProcessInfo.processInfo.systemUptime
        sessionQueue.async { [self] in
            isCapturing = true
            whenFocused(by: .now() + Self.focusPatience) { [self] in
                take(CaptureInfo(shot: shot, angle: rotationAngle, uprightTurns: uprightTurns, equivalent: equivalent,
                                 pressedAt: pressedAt, focusWait: ProcessInfo.processInfo.systemUptime - pressedAt))
            }
        }
    }

    /// 카메라의 반셔터처럼, 렌즈가 멈추면 이어서 부른다. `deadline`이 지나면 멈추지 않았어도 부른다.
    private func whenFocused(by deadline: DispatchTime, exposed: Bool = false, then action: @escaping () -> Void) {
        let now = DispatchTime.now()
        guard session.isRunning, let device = input?.device, now < deadline,
              device.isAdjustingFocus || exposed && device.isAdjustingExposure || now < focusedAt + Self.focusDelay else { return action() }
        sessionQueue.asyncAfter(deadline: now + 0.02) { [self] in whenFocused(by: deadline, exposed: exposed, then: action) }
    }

    private func take(_ info: CaptureInfo) {
        guard session.isRunning, let connection = photoOutput.connection(with: .video), connection.isActive else {
            isCapturing = false
            onPhoto?(.failure(CaptureError.cameraUnavailable), info)
            onCaptureFinished?()
            return
        }
        if connection.isVideoRotationAngleSupported(info.angle) {
            connection.videoRotationAngle = info.angle
        }
        pending = info
        pending.focus = subject ?? focusPoint // 초점을 기다리는 동안에도 물체는 움직인다
        pending.focusSource = focusSource
        if let device = input?.device {
            lockFocus(of: device)
            pending.lensPosition = device.lensPosition
            pending.diopters = Self.diopters(of: device)
            pending.smudge = device.isLensSmudged.map { $0 ? 1 : 0 } ?? -1
        }
        isDelivered = false
        pending.depth = onShoot?()
        pending.mark("call")
        photoOutput.capturePhoto(with: makeSettings(usesRAW: info.shot.usesRAW), delegate: self)
    }

    /// 렌즈 위치로 초점 거리를 어림한다. 렌즈는 거리의 역수에 비례해 움직인다.
    /// 무한히 먼 곳의 위치는 애플이 알려 주지 않아 아이폰 15 프로로 찍은 먼 풍경 4장(0.757~0.776)에 맞췄다. 기종마다 조금 다를 수 있다.
    /// 실제보다 높으면 먼 곳을 몇 미터 앞으로 잘못 보고 앞을 지나치게 흐리므로, 확실하지 않으면 낮은 쪽이 안전하다.
    /// 앞면 카메라는 렌즈 위치와 거리의 관계를 모른다. 팔 길이(50cm)로 두고, 얼굴이 있으면 현상할 때 얼굴의 크기로 다시 잰다.
    private static func diopters(of device: AVCaptureDevice) -> Float {
        guard device.position == .back else { return 2 }
        let infinity: Float = 0.775
        let closest = device.minimumFocusDistance > 0 ? Float(device.minimumFocusDistance) / 1000 : 0.2
        return max(0, 1 - device.lensPosition / infinity) / closest
    }

    private func makeSettings(usesRAW: Bool) -> AVCapturePhotoSettings {
        let settings = chooseFormat(usesRAW: usesRAW)
        settings.photoQualityPrioritization = .speed // 다중 프레임 합성·강한 샤프닝 최소화
        settings.flashMode = .off
        if #available(iOS 18.0, *), photoOutput.isShutterSoundSuppressionSupported {
            settings.isShutterSoundSuppressionEnabled = true // 지원하지 않는 기기에서 켜면 앱이 종료된다
        }
        return settings
    }

    private func chooseFormat(usesRAW: Bool) -> AVCapturePhotoSettings {
        // 아이폰의 처리를 거치지 않은 RAW로 찍는다. 지원하지 않는 기기이거나 껐을 때만 보통 사진으로 찍는다.
        if usesRAW, let raw = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }) {
            return AVCapturePhotoSettings(rawPixelFormatType: raw)
        }
        return photoOutput.availablePhotoCodecTypes.contains(.hevc)
            ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            : AVCapturePhotoSettings()
    }

    // MARK: - 초점을 맞출 곳

    /// 누른 물체에 초점을 맞추고 따라간다. `point`는 영상 기준 0~1 좌표(좌상단 원점)다.
    /// `locks`면 초점과 노출이 잡힌 뒤 고정한다. 그 뒤에는 구도를 바꿔도 `unlock`을 부를 때까지 그대로다.
    func focus(at point: CGPoint, locks: Bool) {
        whenIdle { [self] in
            clearFocus()
            focusSource = locks ? .locked : .following
            subject = sensorPoint(point)
            setPointOfInterest(sensorPoint(point))
            tracker.follow(point, report: makeReport())
            guard locks else { return }
            let id = focusID
            whenFocused(by: .now() + Self.focusPatience, exposed: true) { [self] in
                if id == focusID { holdLens() }
            }
        }
    }

    /// 길게 눌러 고정한 초점을 풀고 자동으로 돌아간다.
    func unlock() {
        whenIdle { [self] in focusAutomatically() }
    }

    /// 화각이 바뀌어도 초점은 그대로 둔다. 초점이 사진 밖에 놓였을 때만 자동으로 돌아간다.
    func show(_ focal: FocalLength) {
        sessionQueue.async { [self] in
            self.focal = focal
            tracker.look(within: area)
            // 따라가던 물체가 밖으로 나갔는지는 tracker가 알려 준다.
            guard focusSource == .auto || focusSource == .lost, !area.contains(sensorPoint(focusPoint)) else { return }
            whenIdle { [self] in focusAutomatically() }
        }
    }

    /// 영상을 똑바로 세우려면 시계 방향으로 90도씩 몇 번 돌려야 하는지 알린다.
    func turn(_ turns: Int) { tracker.turn(turns) }

    /// 물체를 놓친 뒤 구도가 크게 바뀌면 자동으로 돌아간다.
    func sceneChanged() {
        whenIdle { [self] in
            if focusSource == .lost { focusAutomatically() }
        }
    }

    /// 장면의 주된 물체를 찾아 맞춘다. 셀카에서는 아이폰이 얼굴을 찾는다.
    private func focusAutomatically() {
        clearFocus()
        setPointOfInterest(Self.center)
        if input?.device.position == .back { tracker.search(report: makeReport()) }
    }

    private func clearFocus() {
        tracker.stop()
        focusID += 1
        focusSource = .auto
        subject = nil
        held = nil
    }

    private func makeReport() -> (SubjectTracker.Event) -> Void {
        let id = focusID
        return { [weak self] event in
            guard let self else { return }
            sessionQueue.async { self.subjectChanged(event, id: id) }
        }
    }

    private func subjectChanged(_ event: SubjectTracker.Event, id: Int) {
        guard id == focusID else { return }
        switch event {
        case .found(let point):
            // 밝기는 장면 전체로 재던 대로 두고 렌즈만 옮긴다.
            let place = sensorPoint(point)
            if !isCapturing, isAway(place, by: 1) { setPointOfInterest(place, exposes: false) }
        case .moved(let point):
            // 손떨림에는 렌즈를 움직이지 않고, 초점 영역의 3할보다 많이 벗어나면 다시 맞춘다. 찍는 중에는 그대로 둔다.
            let place = sensorPoint(point)
            subject = place
            if !isCapturing, focusSource == .following, isAway(place, by: 0.3) { setPointOfInterest(place) }
        case .lost where focusSource == .locked:
            break // 렌즈는 고정돼 있다. 마지막 자리를 선명하게 둔다
        case .left where focusSource == .locked:
            subject = nil
            focusPoint = Self.center
        case .lost:
            // 마지막 자리에 두고, 구도가 크게 바뀌면 자동으로 돌아간다.
            focusSource = .lost
            settle(id: id) { [self] in setPointOfInterest(subject ?? Self.center, monitorChanges: true) }
        case .left:
            focusSource = .lost
            settle(id: id) { [self] in focusAutomatically() }
        }
    }

    /// 렌즈가 보는 곳에서 초점 영역의 `share`배보다 많이 떨어져 있으면 true.
    private func isAway(_ place: CGPoint, by share: CGFloat) -> Bool {
        abs(place.x - focusPoint.x) > Self.focusWidth * share || abs(place.y - focusPoint.y) > Self.focusWidth * 4 / 3 * share
    }

    /// 찍는 중이면 끝난 뒤에 처리한다. 그사이 다른 곳을 눌렀으면 그쪽을 따른다.
    private func settle(id: Int, then change: @escaping () -> Void) {
        guard isCapturing else { return change() }
        guard postponedFocus == nil else { return }
        postponedFocus = { [self] in if id == focusID { change() } }
    }

    /// 초점을 바꾸는 일은 찍는 중이면 끝난 뒤로 미룬다.
    private func whenIdle(_ change: @escaping () -> Void) {
        sessionQueue.async { [self] in
            if isCapturing { postponedFocus = change } else { change() }
        }
    }

    /// 영상과 센서의 좌표를 서로 바꾼다. 셀카 영상은 센서를 위아래로 뒤집은 모습이다(반 바퀴 돌린 뒤 거울처럼 뒤집음).
    private func sensorPoint(_ point: CGPoint) -> CGPoint {
        input?.device.position == .front ? CGPoint(x: point.x, y: 1 - point.y) : point
    }

    /// 영상에서 사진에 담기는 영역(0~1).
    private var area: CGRect {
        let whole = CGRect(x: 0, y: 0, width: 4000, height: 3000)
        return Frame.share(of: Frame.area(in: whole, equivalent: equivalent, focal: focal), in: whole)
    }

    // MARK: - 구성

    private func configure(_ position: AVCaptureDevice.Position) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw CaptureError.cameraUnavailable
        }
        let newInput = try AVCaptureDeviceInput(device: device)

        session.beginConfiguration()
        do {
            defer { session.commitConfiguration() }
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            if let input { session.removeInput(input) }
            guard session.canAddInput(newInput) else {
                if let input { session.addInput(input) }
                throw CaptureError.cameraUnavailable
            }
            session.addInput(newInput)
            if input == nil {
                guard session.canAddOutput(photoOutput), session.canAddOutput(videoOutput) else {
                    session.removeInput(newInput)
                    throw CaptureError.cameraUnavailable
                }
                session.addOutput(photoOutput)
                photoOutput.maxPhotoQualityPrioritization = .speed
                videoOutput.alwaysDiscardsLateVideoFrames = true
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
                videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
                session.addOutput(videoOutput)
            }
            if let connection = videoOutput.connection(with: .video) {
                // 촬영 화면이 가로라서 뒷면은 센서 방향 그대로 쓴다. 앞면 센서는 거꾸로 놓여 있고, 화면은 거울처럼 보여 준다.
                // 둘 중 하나만 끄면 세로나 가로로 들었을 때 거꾸로 보인다. 바꾸면 sensorPoint도 함께 고친다.
                let isFront = position == .front, angle: CGFloat = isFront ? 180 : 0
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false // 먼저 끄지 않고 아래 값을 바꾸면 앱이 종료된다
                    connection.isVideoMirrored = isFront
                }
            }
            // 여기서는 뒤집지 않는다. RAW에도 똑같이 적용되도록 셀카의 좌우 반전은 현상할 때 한다.
            if let connection = photoOutput.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        input = newInput
        applyDefaults(to: device)
    }

    /// 렌즈 얼룩 찾기와 카메라의 환산 화각. 노출은 아이폰의 자동 노출에 맡긴다.
    /// 카메라 줌을 쓰면 RAW를 찍을 때 앱이 종료되므로, 화각은 받은 이미지를 잘라서 맞춘다.
    private func applyDefaults(to device: AVCaptureDevice) {
        if (try? device.lockForConfiguration()) != nil {
            // 켜는 데 오래 걸려서 카메라를 시작하기 전에 켠다. 1분마다 한 번 확인한다.
            if #available(iOS 26.0, *), device.activeFormat.isCameraLensSmudgeDetectionSupported {
                device.setCameraLensSmudgeDetectionEnabled(true, detectionInterval: CMTime(value: 60, timescale: 1))
            }
            device.unlockForConfiguration()
        }
        // 긴 변의 화각을 필름 긴 변 36mm(절반 18mm)에 견준다.
        let halfFOV = CGFloat(device.activeFormat.videoFieldOfView) * .pi / 360
        guard halfFOV > 0 else { return }
        videoQueue.sync { equivalent = 18 / tan(halfFOV) }
    }

    /// `exposes`가 false면 밝기는 재던 대로 둔다.
    private func setPointOfInterest(_ point: CGPoint, exposes: Bool = true, monitorChanges: Bool = false) {
        guard let device = input?.device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        focusPoint = point
        aim(device)
        // 기본값도 한가운데다. 같은 값이라도 다시 넣으면 밝기를 재는 방식이 달라질 수 있어 바뀔 때만 넣는다.
        if exposes, device.exposurePointOfInterest != point || device.exposureMode != .continuousAutoExposure, device.isExposurePointOfInterestSupported,
           device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposurePointOfInterest = point
            device.exposureMode = .continuousAutoExposure
        }
        device.isSubjectAreaChangeMonitoringEnabled = monitorChanges
    }

    // MARK: - 렌즈. 작은 한 곳에 맞추고, 셔터를 누르면 찍는 동안 고정한다.

    /// 카메라가 켜질 때마다 부른다. 길게 눌러 고정한 초점은 카메라를 바꾸지 않는 한 그대로 둔다.
    private func startFocus(isNewCamera: Bool) {
        isCapturing = false
        postponedFocus = nil
        guard focusSource == .locked, !isNewCamera, let held, let device = input?.device,
              (try? device.lockForConfiguration()) != nil else { return focusAutomatically() }
        defer { device.unlockForConfiguration() }
        focusID += 1
        subject = nil
        focusPoint = Self.center
        if device.isLockingFocusWithCustomLensPositionSupported { device.setFocusModeLocked(lensPosition: held.lens, completionHandler: nil) }
        if device.isExposureModeSupported(.custom) {
            device.setExposureModeCustom(duration: held.duration, iso: held.iso, completionHandler: nil)
        }
    }

    /// 지금의 초점과 노출을 고정한다.
    private func holdLens() {
        guard let device = input?.device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        held = (device.lensPosition, device.exposureDuration, device.iso)
        if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
        if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
    }

    /// 렌즈가 `focusPoint`를 계속 따라가게 한다. `device`를 잠근 채 부른다.
    private func aim(_ device: AVCaptureDevice) {
        guard device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) else { return }
        // 아이폰은 얼굴을 먼저 찾는데, 잘라 낸 바깥의 얼굴도 잡아서 사진 속 어디에도 초점이 맞지 않게 된다. 그래서 끈다.
        // 셀카에서는 찍는 사람이 피사체이므로 켜 두고, 다른 곳을 누르면 끈다.
        device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false // 먼저 끄지 않고 아래 값을 바꾸면 앱이 종료된다
        device.isFaceDrivenAutoFocusEnabled = device.position == .front && focusSource == .auto
        if #available(iOS 26.0, *), device.isFocusRectOfInterestSupported {
            let least = device.minFocusRectOfInterestSize // 이보다 작으면 앱이 종료된다
            let width = max(Self.focusWidth, least.width), height = max(Self.focusWidth * 4 / 3, least.height)
            device.focusRectOfInterest = CGRect(x: min(max(focusPoint.x - width / 2, 0), 1 - width),
                                                y: min(max(focusPoint.y - height / 2, 0), 1 - height), width: width, height: height)
        } else {
            device.focusPointOfInterest = focusPoint
        }
        device.focusMode = .continuousAutoFocus // 다시 넣어야 위의 값이 적용된다
        focusedAt = .now()
    }

    /// 찍는 동안 렌즈가 움직이지 않게 한다. 흐림을 계산할 때 쓰는 렌즈 위치도 찍힌 사진과 같아진다.
    private func lockFocus(of device: AVCaptureDevice) {
        guard device.isFocusModeSupported(.locked), (try? device.lockForConfiguration()) != nil else { return }
        device.focusMode = .locked
        device.unlockForConfiguration()
    }

    /// 촬영이 끝나면 고정을 풀고, 그동안 미룬 초점 요청을 처리한다.
    private func unlockFocus() {
        isCapturing = false
        if let postponedFocus {
            self.postponedFocus = nil
            return postponedFocus()
        }
        guard focusSource != .locked, let device = input?.device, device.isFocusModeSupported(.continuousAutoFocus),
              (try? device.lockForConfiguration()) != nil else { return }
        device.focusMode = .continuousAutoFocus
        device.unlockForConfiguration()
        focusedAt = .now()
    }
}

extension CaptureService: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        tracker.update(buffer)
        onFrame?(CIImage(cvPixelBuffer: buffer), equivalent)
    }
}

extension CaptureService: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        pending.mark("open")
        muteShutter()
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        pending.mark("close")
        muteShutter()
    }

    /// 한국과 일본 아이폰은 셔터음 끄기 기능이 막혀 있어, 재생되기 직전의 시스템 셔터음을 해제한다.
    /// 애플이 문서로 약속한 방법은 아니라서 iOS가 바뀌면 소리가 다시 날 수 있다.
    private func muteShutter() {
        if #available(iOS 18.0, *), photoOutput.isShutterSoundSuppressionSupported { return }
        AudioServicesDisposeSystemSoundID(1108)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        isDelivered = true
        pending.captureTime = ProcessInfo.processInfo.systemUptime - pending.pressedAt
        if let error {
            onPhoto?(.failure(error), pending)
        } else {
            onPhoto?(.success(photo), pending)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        // 사진 없이 끝난 촬영도 알려야 처리 중 표시가 멈춘다.
        if !isDelivered {
            isDelivered = true
            onPhoto?(.failure(error ?? CaptureError.cameraUnavailable), pending)
        }
        sessionQueue.async { [self] in unlockFocus() }
        onCaptureFinished?()
    }
}
