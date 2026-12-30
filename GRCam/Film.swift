import SwiftUI

/// 리코의 색 위에 입히는 필름 색. AmelieCam의 세 앱에서 만든 LUT를 버전까지 모두 담았다.
enum Film: String, CaseIterable, Identifiable {
    case tno, gnr, pny

    var id: Self { self }

    var name: String {
        switch self {
        case .tno: "T&O"
        case .gnr: "G&R"
        case .pny: "P&Y"
        }
    }

    /// LUT 파일은 Assets의 LUT 폴더에 `tno1`처럼 필름과 버전을 이은 이름으로 있다. Tools/make_luts.py가 만든다.
    var versionCount: Int {
        switch self {
        case .tno: 5
        case .gnr: 7
        case .pny: 4
        }
    }

    /// 스위치를 켰을 때의 두 색. 세 앱의 아이콘에서 가져왔다.
    var accents: (tail: Color, head: Color) {
        switch self {
        case .tno: (Self.color(0x2F8A7A), Self.color(0xE68539))
        case .gnr: (Self.color(0x4F9B35), Self.color(0xCD4435))
        case .pny: (Self.color(0x7A62CF), Self.color(0xDCC23C))
        }
    }

    private static func color(_ hex: Int) -> Color {
        Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// gr_engine.c의 룩. 만든 뒤에는 바뀌지 않아 여러 스레드에서 함께 읽어도 된다.
final class Look: @unchecked Sendable {
    let pointer: OpaquePointer

    /// 필름과 인화지를 모두 껐으면 nil. LUT 파일이 빠졌는지는 Tools/check/check.js가 확인한다.
    init?(_ shot: ShotSettings) {
        let lut = shot.film.flatMap { NSDataAsset(name: "\($0.rawValue)\(shot.version(of: $0) + 1)")?.data }
        guard lut != nil || shot.usesPrint else { return nil }
        let created: OpaquePointer?
        if let lut {
            created = lut.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OpaquePointer? in
                gr_look_create(raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count), shot.usesPrint ? 1 : 0)
            }
        } else {
            created = gr_look_create(nil, 0, 1)
        }
        guard let created else { return nil }
        pointer = created
    }

    deinit { gr_look_destroy(pointer) }
}
