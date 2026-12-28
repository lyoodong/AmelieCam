import AVFoundation
import CoreLocation
import SwiftUI

/// 뷰파인더 위아래에 보여 주는 촬영 정보. 자주 바뀌므로 따로 관찰해 카메라 화면 전체가 다시 그려지지 않게 한다.
/// 위치는 화면에 도시 이름을 보여 주는 데만 쓰고 저장하는 사진에는 넣지 않는다.
@MainActor
final class ShotInfo: NSObject, ObservableObject {
    /// 카메라와 기기에서 읽은 값. 읽지 못한 값은 빈 문자열이고, 화면에서 자리만 비워 둔다.
    struct Readings: Equatable {
        var battery = ""
        var iso = ""
        var aperture = ""
        var speed = ""
    }

    @Published private(set) var place = ""
    @Published private(set) var readings = Readings()

    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()

    /// 카메라가 켜질 때마다 부른다. 위치 권한은 처음 한 번만 묻는다.
    func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        if manager.delegate == nil {
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyKilometer // 도시 이름만 필요하다
        }
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else {
            locate()
        }
    }

    func update(from device: AVCaptureDevice) {
        var new = Readings()
        let level = UIDevice.current.batteryLevel // 알 수 없으면 -1
        if level >= 0 { new.battery = "\(Int((level * 100).rounded()))%" }
        new.iso = "ISO \(Int(device.iso.rounded()))"
        new.aperture = "f/\(Self.trimmed(Double(device.lensAperture)))"
        new.speed = Self.speed(device.exposureDuration.seconds)
        if new != readings { readings = new } // 값이 그대로면 화면을 다시 그리지 않는다
    }

    /// 1.6 → "1.6", 1.78 → "1.78"
    private static func trimmed(_ value: Double) -> String {
        let text = String(format: "%.2f", value)
        return text.hasSuffix("0") ? String(text.dropLast()) : text
    }

    private static func speed(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        return seconds < 0.4 ? "1/\(Int((1 / seconds).rounded())) s" : String(format: "%.1f s", seconds)
    }

    private func locate() {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: manager.requestLocation()
        case .denied, .restricted: place = ""
        default: break
        }
    }

    private func name(_ location: CLLocation) {
        geocoder.reverseGeocodeLocation(location, preferredLocale: Locale(identifier: "en_US")) { [weak self] marks, _ in
            guard let mark = marks?.first else { return } // 인터넷이 없으면 전에 찾은 이름을 그대로 둔다
            let city = mark.locality ?? mark.administrativeArea, country = mark.country
            // 싱가포르처럼 도시와 나라 이름이 같으면 한 번만 쓴다.
            let names = city == country ? [country] : [city, country]
            let text = names.compactMap { $0 }.joined(separator: ", ").uppercased()
            DispatchQueue.main.async { self?.place = text }
        }
    }
}

extension ShotInfo: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        DispatchQueue.main.async { self.locate() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        DispatchQueue.main.async { self.name(location) }
    }

    /// 위치를 찾지 못하면 자리를 비워 둔다.
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

/// 뷰파인더의 위나 아래 여백에 놓는 한 줄. 왼쪽, 가운데, 오른쪽 세 칸이다.
struct ShotInfoLine: View {
    enum Edge { case top, bottom }

    @ObservedObject var info: ShotInfo
    let edge: Edge

    var body: some View {
        let readings = info.readings
        let texts = edge == .top ? [info.place, readings.battery, ""] : [readings.iso, readings.aperture, readings.speed]
        HStack(spacing: 8) {
            Text(texts[0]).frame(maxWidth: .infinity, alignment: .leading)
            Text(texts[1])
            Text(texts[2]).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .tracking(0.4)
        .lineLimit(1)
        .foregroundStyle(.white.opacity(0.85))
        .allowsHitTesting(false)
    }
}
