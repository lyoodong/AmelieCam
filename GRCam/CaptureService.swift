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
    /// 세션을 시작하기 전에 한 번만 정한다.
    private var equivalent: CGFloat = 24
    /// 노출 보정(EV). 하이라이트를 지키려고 여기에 -0.3EV를 더한다.
    private var exposure: Float = 0
    /// 이번 촬영의 결과를 넘겼으면 true.
    private var isDelivered = false

    func start(completion: @escaping (Result<AVCaptureDevice, Error>) -> Void) {
        sessionQueue.async { [self] in
            do {
                if input == nil { try configure() }
                if !session.isRunning { session.startRunning() }
                completion(.success(input!.device))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func capture(_ shot: ShotSettings, rotationAngle: CGFloat, uprightTurns: Int) {
        sessionQueue.async { [self] in
            guard session.isRunning, let connection = photoOutput.connection(with: .video), connection.isActive else {
                onPhoto?(.failure(CaptureError.cameraUnavailable), CaptureInfo(shot: shot))
                onCaptureFinished?()
                return
            }
            if connection.isVideoRotationAngleSupported(rotationAngle) {
                connection.videoRotationAngle = rotationAngle
            }
            pending = CaptureInfo(shot: shot, angle: rotationAngle, uprightTurns: uprightTurns, equivalent: equivalent)
            if let device = input?.device {
                pending.lensPosition = device.lensPosition
                pending.diopters = Self.diopters(of: device)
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
    }

    /// 렌즈 위치로 초점 거리를 어림한다. 렌즈는 거리의 역수에 비례해 움직인다.
    /// 무한히 먼 곳의 위치는 애플이 알려 주지 않아 아이폰 15 프로로 찍은 먼 풍경 4장(0.757~0.776)에 맞췄다. 기종마다 조금 다를 수 있다.
    /// 실제보다 높으면 먼 곳을 몇 미터 앞으로 잘못 보고 앞을 지나치게 흐리므로, 확실하지 않으면 낮은 쪽이 안전하다.
    private static func diopters(of device: AVCaptureDevice) -> Float {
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

    /// `point`는 가로 프리뷰 이미지 기준 0~1 좌표(좌상단 원점). 센서 좌표와 같다.
    func focus(at point: CGPoint) {
        sessionQueue.async { [self] in
            guard let device = input?.device else { return }
            setPointOfInterest(point, on: device, monitorChanges: true)
        }
    }

    func setExposure(_ value: Float) {
        sessionQueue.async { [self] in
            exposure = value
            if let device = input?.device { applyExposure(to: device) }
        }
    }

    // MARK: - 구성

    private func configure() throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CaptureError.cameraUnavailable
        }
        let newInput = try AVCaptureDeviceInput(device: device)

        session.beginConfiguration()
        do {
            defer { session.commitConfiguration() }
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            guard session.canAddInput(newInput) else { throw CaptureError.cameraUnavailable }
            session.addInput(newInput)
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
            if let connection = videoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(0) {
                connection.videoRotationAngle = 0 // 촬영 화면이 가로라서 센서 방향 그대로 쓴다
            }
        }
        input = newInput
        applyDefaults(to: device)
    }

    private func applyExposure(to device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let bias = min(max(exposure - 0.3, device.minExposureTargetBias), device.maxExposureTargetBias)
        device.setExposureTargetBias(bias, completionHandler: nil)
    }

    /// 노출 보정과 카메라의 환산 화각.
    /// 카메라 줌을 쓰면 RAW를 찍을 때 앱이 종료되므로, 화각은 받은 이미지를 잘라서 맞춘다.
    private func applyDefaults(to device: AVCaptureDevice) {
        applyExposure(to: device)
        // 긴 변의 화각을 필름 긴 변 36mm(절반 18mm)에 견준다.
        let halfFOV = CGFloat(device.activeFormat.videoFieldOfView) * .pi / 360
        guard halfFOV > 0 else { return }
        equivalent = 18 / tan(halfFOV)
    }

    private func setPointOfInterest(_ point: CGPoint, on device: AVCaptureDevice, monitorChanges: Bool) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusPointOfInterest = point
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposurePointOfInterest = point
            device.exposureMode = .continuousAutoExposure
        }
        device.isSubjectAreaChangeMonitoringEnabled = monitorChanges
    }

    /// 구도가 크게 바뀌면 탭한 초점을 풀고 중앙으로 되돌린다.
    func resetFocus() {
        sessionQueue.async { [self] in
            guard let device = input?.device else { return }
            setPointOfInterest(CGPoint(x: 0.5, y: 0.5), on: device, monitorChanges: false)
        }
    }
}

extension CaptureService: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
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
        onCaptureFinished?()
    }
}
