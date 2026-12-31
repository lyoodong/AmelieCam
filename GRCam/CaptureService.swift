import AudioToolbox
import AVFoundation
import CoreImage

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
    /// 셔터를 누르고 초점이 잡힐 때까지 기다린 시간(초).
    var focusWait = 0.0
    /// 눌러서 고른 물체를 찍는 순간까지 따라가고 있었으면 true.
    var isFollowing = false
    /// 렌즈에 얼룩이 있으면 1, 없으면 0, 아이폰이 아직 모르거나 알려 주지 않으면 -1.
    var smudge = -1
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
    /// 누르지 않았을 때 렌즈가 보는 곳.
    private static let center = CGPoint(x: 0.5, y: 0.5)
    private var focusPoint = center
    /// 눌러서 고른 물체가 지금 있는 곳. 센서 기준 0~1 좌표이고, 누르지 않았으면 nil.
    private var subject: CGPoint?
    private let tracker = SubjectTracker()
    /// 물체를 따라가고 있으면 true.
    private var isFollowing = false
    /// 누를 때마다 바뀐다. 전에 따라가던 물체의 소식을 걸러 낸다.
    private var followID = 0
    /// 렌즈에 마지막으로 초점을 맡긴 때.
    private var focusedAt = DispatchTime.now()
    /// 셔터를 누른 뒤부터 촬영이 끝날 때까지 true. 그동안 들어온 초점 요청은 끝난 뒤에 처리한다.
    private var isCapturing = false
    private var postponedFocus: (() -> Void)?

    /// 앞면이나 뒷면 카메라를 켠다. 다른 쪽이 켜져 있으면 바꾼다.
    func start(isSelfie: Bool, completion: @escaping (Result<AVCaptureDevice, Error>) -> Void) {
        sessionQueue.async { [self] in
            do {
                let position: AVCaptureDevice.Position = isSelfie ? .front : .back
                let isNew = input?.device.position != position
                if isNew { try configure(position) }
                if isNew || !session.isRunning {
                    if !session.isRunning { session.startRunning() }
                    startFocus()
                }
                completion(.success(input!.device))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            forgetSubject()
            if session.isRunning { session.stopRunning() }
        }
    }

    func capture(_ shot: ShotSettings, rotationAngle: CGFloat, uprightTurns: Int) {
        sessionQueue.async { [self] in
            isCapturing = true
            let pressed = DispatchTime.now()
            whenFocused(by: pressed + Self.focusPatience) { [self] in
                let waited = Double(DispatchTime.now().uptimeNanoseconds - pressed.uptimeNanoseconds) / 1e9
                take(CaptureInfo(shot: shot, angle: rotationAngle, uprightTurns: uprightTurns, equivalent: equivalent, focusWait: waited))
            }
        }
    }

    /// 카메라의 반셔터처럼, 렌즈가 멈추면 이어서 부른다. `deadline`이 지나면 멈추지 않았어도 부른다.
    private func whenFocused(by deadline: DispatchTime, then action: @escaping () -> Void) {
        let now = DispatchTime.now()
        guard session.isRunning, let device = input?.device, now < deadline,
              device.isAdjustingFocus || now < focusedAt + Self.focusDelay else { return action() }
        sessionQueue.asyncAfter(deadline: now + 0.02) { [self] in whenFocused(by: deadline, then: action) }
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
        pending.shot.focus = subject // 초점을 기다리는 동안에도 물체는 움직인다
        pending.isFollowing = isFollowing
        if let device = input?.device {
            lockFocus(of: device)
            pending.lensPosition = device.lensPosition
            pending.diopters = Self.diopters(of: device)
            pending.smudge = device.isLensSmudged.map { $0 ? 1 : 0 } ?? -1
        }
        isDelivered = false

        let settings = makeSettings()
        settings.photoQualityPrioritization = .speed // 다중 프레임 합성·강한 샤프닝 최소화
        settings.flashMode = .off
        if #available(iOS 18.0, *), photoOutput.isShutterSoundSuppressionSupported {
            settings.isShutterSoundSuppressionEnabled = true // 지원하지 않는 기기에서 켜면 앱이 종료된다
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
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

    private func makeSettings() -> AVCapturePhotoSettings {
        // 아이폰의 처리를 거치지 않은 RAW로 찍는다. 지원하지 않는 기기에서만 보통 사진으로 찍는다.
        if let raw = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }) {
            return AVCapturePhotoSettings(rawPixelFormatType: raw)
        }
        return photoOutput.availablePhotoCodecTypes.contains(.hevc)
            ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            : AVCapturePhotoSettings()
    }

    /// 누른 물체에 초점을 맞추고 따라간다. `point`는 영상 기준 0~1 좌표(좌상단 원점), `area`는 사진에 담기는 영역이다.
    func focus(at point: CGPoint, within area: CGRect) {
        whenIdle { [self] in
            forgetSubject()
            subject = sensorPoint(point)
            setPointOfInterest(sensorPoint(point), monitorChanges: false)
            isFollowing = true
            let id = followID
            tracker.follow(point, within: area) { [weak self] event in
                guard let self else { return }
                sessionQueue.async { self.subjectChanged(event, id: id) }
            }
        }
    }

    private func subjectChanged(_ event: SubjectTracker.Event, id: Int) {
        guard id == followID else { return }
        switch event {
        case .moved(let point):
            let place = sensorPoint(point)
            subject = place
            // 손떨림에는 렌즈를 움직이지 않고, 초점 영역의 3할보다 많이 벗어나면 다시 맞춘다. 찍는 중에는 그대로 둔다.
            if !isCapturing, abs(place.x - focusPoint.x) > Self.focusWidth * 0.3 || abs(place.y - focusPoint.y) > Self.focusWidth * 0.4 {
                setPointOfInterest(place, monitorChanges: false)
            }
        case .lost:
            // 마지막 자리에 두고, 구도가 크게 바뀌면 한가운데로 되돌린다.
            stopFollowing(id: id) { [self] in setPointOfInterest(subject ?? Self.center, monitorChanges: true) }
        case .left:
            stopFollowing(id: id) { [self] in
                forgetSubject()
                setPointOfInterest(Self.center, monitorChanges: false)
            }
        }
    }

    /// 찍는 중이면 끝난 뒤에 처리한다. 그사이 다른 곳을 눌렀으면 그쪽을 따른다.
    private func stopFollowing(id: Int, then change: @escaping () -> Void) {
        isFollowing = false
        guard isCapturing else { return change() }
        guard postponedFocus == nil else { return }
        postponedFocus = { [self] in if id == followID { change() } }
    }

    /// 영상과 센서의 좌표를 서로 바꾼다. 셀카 영상은 센서를 위아래로 뒤집은 모습이다(반 바퀴 돌린 뒤 거울처럼 뒤집음).
    private func sensorPoint(_ point: CGPoint) -> CGPoint {
        input?.device.position == .front ? CGPoint(x: point.x, y: 1 - point.y) : point
    }

    private func forgetSubject() {
        tracker.stop()
        followID += 1
        isFollowing = false
        subject = nil
    }

    /// 초점을 바꾸는 일은 찍는 중이면 끝난 뒤로 미룬다.
    private func whenIdle(_ change: @escaping () -> Void) {
        sessionQueue.async { [self] in
            if isCapturing { postponedFocus = change } else { change() }
        }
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
                let isFront = position == .front, angle: CGFloat = isFront ? 180 : 0
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false // 먼저 끄지 않고 아래 값을 바꾸면 앱이 종료된다
                    connection.isVideoMirrored = isFront
                }
            }
            // 저장하는 사진은 뒤집지 않는다. 글자가 바로 읽히고 아이폰 기본 카메라의 처음 설정과 같다.
            if let connection = photoOutput.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        input = newInput
        applyDefaults(to: device)
    }

    /// 하이라이트 보호용 -0.3EV, 렌즈 얼룩 찾기, 카메라의 환산 화각.
    /// 카메라 줌을 쓰면 RAW를 찍을 때 앱이 종료되므로, 화각은 받은 이미지를 잘라서 맞춘다.
    private func applyDefaults(to device: AVCaptureDevice) {
        if (try? device.lockForConfiguration()) != nil {
            let bias = min(max(-0.3, device.minExposureTargetBias), device.maxExposureTargetBias)
            device.setExposureTargetBias(bias, completionHandler: nil)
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

    private func setPointOfInterest(_ point: CGPoint, monitorChanges: Bool) {
        guard let device = input?.device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        focusPoint = point
        aim(device)
        // 기본값도 한가운데다. 같은 값이라도 다시 넣으면 밝기를 재는 방식이 달라질 수 있어 바뀔 때만 넣는다.
        if device.exposurePointOfInterest != point, device.isExposurePointOfInterestSupported,
           device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposurePointOfInterest = point
            device.exposureMode = .continuousAutoExposure
        }
        device.isSubjectAreaChangeMonitoringEnabled = monitorChanges
    }

    // MARK: - 렌즈. 카메라처럼 작은 한 점에 맞추고, 셔터를 누르면 고정한다.

    /// 누르지 않았을 때 렌즈가 사진 한가운데를 보게 한다. 카메라가 새로 켜질 때마다 부른다.
    private func startFocus() {
        isCapturing = false
        postponedFocus = nil
        forgetSubject()
        setPointOfInterest(Self.center, monitorChanges: false)
    }

    /// 렌즈가 `focusPoint`를 계속 따라가게 한다. `device`를 잠근 채 부른다.
    private func aim(_ device: AVCaptureDevice) {
        guard device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) else { return }
        // 아이폰은 얼굴을 먼저 찾는데, 잘라 낸 바깥의 얼굴도 잡아서 사진 속 어디에도 초점이 맞지 않게 된다. 그래서 끈다.
        // 셀카에서는 찍는 사람이 피사체이므로 켜 두고, 다른 곳을 누르면 끈다.
        device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false // 먼저 끄지 않고 아래 값을 바꾸면 앱이 종료된다
        device.isFaceDrivenAutoFocusEnabled = device.position == .front && subject == nil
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
        guard let device = input?.device, device.isFocusModeSupported(.continuousAutoFocus),
              (try? device.lockForConfiguration()) != nil else { return }
        device.focusMode = .continuousAutoFocus
        device.unlockForConfiguration()
        focusedAt = .now()
    }

    /// 눌러서 고른 초점을 풀고 한가운데로 되돌린다. 누르지 않았으면 아무것도 하지 않는다.
    func resetFocus() {
        whenIdle { [self] in
            guard subject != nil else { return }
            forgetSubject()
            setPointOfInterest(Self.center, monitorChanges: false)
        }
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
        muteShutter()
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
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
