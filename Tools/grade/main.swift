// 앱의 FilmGradeProcessor를 그대로 호출하는 그레이딩 시험 도구. Tools/grade.sh로 실행한다.
import CoreGraphics
import Foundation
import ImageIO
import Metal

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty else { fail("사용법: bash Tools/grade.sh [--full] 사진...") }
let lutURL = URL(fileURLWithPath: arguments.removeFirst())
var framing = Framing.scope
if arguments.first == "--full" {
    framing = .full
    arguments.removeFirst()
}
guard !arguments.isEmpty else { fail("사용법: bash Tools/grade.sh [--full] 사진...") }
guard let device = MTLCreateSystemDefaultDevice() else { fail("Metal을 사용할 수 없습니다.") }
guard let lut = try? CubeLUT(url: lutURL) else { fail("LUT를 읽을 수 없습니다: \(lutURL.path)") }
let processor = FilmGradeProcessor(device: device, lut: lut)

for path in arguments {
    let url = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: url) else { fail("사진을 읽을 수 없습니다: \(path)") }
    let source = CGImageSourceCreateWithData(data as CFData, nil)
    let metadata = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
    guard let result = processor.encodePhoto(data, metadata: metadata, framing: framing) else {
        fail("사진을 처리하지 못했습니다: \(path)")
    }
    let fileExtension = result.data.starts(with: [0xFF, 0xD8]) ? "jpg" : "heic"
    let suffix = framing == .scope ? "amelie" : "amelie_full"
    let name = url.deletingPathExtension().lastPathComponent
    let output = url.deletingLastPathComponent().appendingPathComponent("\(name)_\(suffix).\(fileExtension)")
    do {
        try result.data.write(to: output)
    } catch {
        fail("저장하지 못했습니다: \(output.path)")
    }
    print(output.path)
}
