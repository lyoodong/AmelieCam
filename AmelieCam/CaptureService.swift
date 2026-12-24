import AVFoundation
import CoreImage

/// AVCaptureSession 담당. 세션 관련 작업은 모두 sessionQueue에서 수행한다.
final class CaptureService: NSObject, @unchecked Sendable {
    enum CaptureError: Error { case cameraUnavailable }

    var onFrame: ((CIImage) -> Void)?
    var onPhoto: ((Result<AVCapturePhoto, Error>, Framing) -> Void)?
    var onCaptureFinished: (() -> Void)?

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let videoQueue = DispatchQueue(label: "camera.video", qos: .userInteractive)
    private var input: AVCaptureDeviceInput?
    private var outputsReady = false
    private var pendingFraming: Framing = .scope

    func start(completion: @escaping (Result<AVCaptureDevice, Error>) -> Void) {
        sessionQueue.async { [self] in
            do {
                if input == nil { try configure(position: .back) }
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

    func switchCamera(completion: @escaping (Result<AVCaptureDevice, Error>) -> Void) {
        sessionQueue.async { [self] in
            guard let current = input else { return completion(.failure(CaptureError.cameraUnavailable)) }
            do {
                try configure(position: current.device.position == .back ? .front : .back)
                completion(.success(input!.device))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func capture(framing: Framing, rotationAngle: CGFloat) {
        sessionQueue.async { [self] in
            guard session.isRunning, let connection = photoOutput.connection(with: .video), connection.isActive else {
                onPhoto?(.failure(CaptureError.cameraUnavailable), framing)
                onCaptureFinished?()
                return
            }
            if connection.isVideoRotationAngleSupported(rotationAngle) {
                connection.videoRotationAngle = rotationAngle
            }
            pendingFraming = framing

            let settings = photoOutput.availablePhotoCodecTypes.contains(.hevc)
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                : AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .speed // 다중 프레임 합성·강한 샤프닝 최소화
            settings.flashMode = .off
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    /// `point`는 세로로 세운 프리뷰 이미지 기준 0~1 좌표(좌상단 원점).
    func focus(at point: CGPoint) {
        sessionQueue.async { [self] in
            guard let device = input?.device else { return }
            // 센서 좌표는 가로 기준이라 축을 바꾼다. 전면은 프리뷰가 좌우 반전되어 있다.
            let sensorPoint = device.position == .front
                ? CGPoint(x: point.y, y: point.x)
                : CGPoint(x: point.y, y: 1 - point.x)
            setPointOfInterest(sensorPoint, on: device, monitorChanges: true)
        }
    }

    // MARK: - 구성

    private func configure(position: AVCaptureDevice.Position) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw CaptureError.cameraUnavailable
        }
        let newInput = try AVCaptureDeviceInput(device: device)
        let oldInput = input

        session.beginConfiguration()
        do {
            defer { session.commitConfiguration() }
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            if let oldInput { session.removeInput(oldInput) }
            guard session.canAddInput(newInput) else {
                if let oldInput { session.addInput(oldInput) }
                throw CaptureError.cameraUnavailable
            }
            session.addInput(newInput)
            input = newInput

            if !outputsReady {
                guard session.canAddOutput(photoOutput), session.canAddOutput(videoOutput) else {
                    session.removeInput(newInput)
                    input = nil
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
                outputsReady = true
            }

            // 입력을 바꾸면 연결도 새로 만들어지므로 매번 다시 설정한다.
            if let connection = videoOutput.connection(with: .video) {
                if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = position == .front
                }
            }
        }
        applyFilmDefaults(to: device)
    }

    /// 하이라이트 보호용 -0.3EV와 후면 35mm 환산 화각.
    private func applyFilmDefaults(to device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }

        let bias = min(max(-0.3, device.minExposureTargetBias), device.maxExposureTargetBias)
        device.setExposureTargetBias(bias, completionHandler: nil)

        guard device.position == .back else { return }
        // 4:3 가로 화각 → 대각 화각 → 35mm 환산 초점거리 (35mm 판형 대각 절반 = 21.63mm)
        let halfFOV = CGFloat(device.activeFormat.videoFieldOfView) * .pi / 360
        guard halfFOV > 0 else { return }
        let equivalentFocalLength = 21.63 / (tan(halfFOV) * 1.25)
        let zoom = max(35 / equivalentFocalLength, device.minAvailableVideoZoomFactor)
        device.videoZoomFactor = min(zoom, device.maxAvailableVideoZoomFactor)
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
        onFrame?(CIImage(cvPixelBuffer: buffer))
    }
}

extension CaptureService: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            onPhoto?(.failure(error), pendingFraming)
        } else {
            onPhoto?(.success(photo), pendingFraming)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        onCaptureFinished?()
    }
}
