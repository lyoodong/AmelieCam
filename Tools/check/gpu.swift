// GPU(Engine.metal)와 C 엔진의 결과가 바이트까지 같은지 검사한다. 맥에서 `sh Tools/check/gpu.sh`로 돌린다.
import Foundation

guard let gpu = GPUEngine.shared else { print("FAIL GPU를 쓸 수 없음"); exit(1) }
var failed = false
func report(_ ok: Bool, _ text: String) {
    if !ok { failed = true }
    print(ok ? "ok  " : "FAIL", text)
}

var state: UInt32 = 1
func random() -> Float {
    state = state &* 1664525 &+ 1013904223
    return Float(state >> 8) / 16777216
}

// 1. 배경 흐림. 가까운 타원 앞뒤로 먼 바닥과 더 가까운 벽이 있다. 줄무늬, 잡음, 하얗게 잘린 점을 넣는다.
for (width, height) in [(2495, 1871), (1871, 2495), (480, 360), (2100, 90), (33, 1025), (3, 200), (1, 1)] {
    for hasSubject in [false, true] {
        let mapWidth = 259, mapHeight = 196
        func isNear(_ x: Int, _ y: Int, of w: Int, _ h: Int) -> Bool {
            let across = (Float(x) / Float(w) - 0.5) / 0.2, down = (Float(y) / Float(h) - 0.6) / 0.35
            return across * across + down * down < 1
        }
        var source = [UInt16](repeating: 0x3C00, count: width * height * 4), depth = [Float](), subject = [UInt8]()
        for y in 0..<height {
            for x in 0..<width {
                for c in 0..<3 {
                    let value = (x / 37 + y / 41) % 23 == 4 ? 3 : 0.3 + 0.25 * sinf(Float(x * (c + 1)) * 0.02) * cosf(Float(y) * 0.03) + 0.1 * random()
                    source[(y * width + x) * 4 + c] = Float16(value).bitPattern
                }
                subject.append(isNear(x, y, of: width, height) ? 255 : 0)
            }
        }
        for y in 0..<mapHeight {
            for x in 0..<mapWidth {
                let floor = 0.6 + 2 * Float(y) / Float(mapHeight) + (x > mapWidth * 4 / 5 ? 7.5 : 0)
                depth.append((isNear(x, y, of: mapWidth, mapHeight) ? 8 : floor) + 0.02 * random())
            }
        }
        func blur(usesGPU: Bool) -> [UInt16]? {
            var result = [UInt16](repeating: 0, count: source.count)
            let focus = [lb_point(x: 0.5, y: 0.6)]
            let succeeded = source.withUnsafeBufferPointer { source in
                depth.withUnsafeBufferPointer { depth in
                    subject.withUnsafeBufferPointer { subject in
                        result.withUnsafeMutableBufferPointer { result -> Bool in
                            guard let job = lb_create(source.baseAddress, Int32(width), Int32(height), depth.baseAddress, Int32(mapWidth), Int32(mapHeight),
                                                      focus, 1, 3, 0.93, hasSubject ? subject.baseAddress : nil, Int32(width), Int32(height),
                                                      result.baseAddress) else { return false }
                            defer { lb_destroy(job) }
                            for pass in 0..<lb_pass_count() {
                                if usesGPU, pass == lb_gather_pass() {
                                    if !gpu.gather(job) { return false }
                                } else {
                                    lb_run(job, pass, 0, lb_pass_rows(job, pass))
                                }
                            }
                            return true
                        }
                    }
                }
            }
            return succeeded ? result : nil
        }
        let expected = blur(usesGPU: false)
        report(expected != nil && expected == blur(usesGPU: true), "배경 흐림 \(width)x\(height)\(hasSubject ? ", 물체" : ""): C와 같음")
    }
}

// 2. 촬영 화면. 아무 색이나 넣어 본다.
let width = 1440, height = 1080
let pixels = (0..<width * height * 4).map { _ in UInt8(random() * 255.99) }
let film = [UInt8](try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
for (name, look) in [("리코의 색", nil), ("인화지", gr_look_create(nil, 0, 1)), ("필름과 인화지", gr_look_create(film, Int32(film.count), 1))] {
    guard let view = gr_view_create(0.83, 0.95, 0.06, look), let table = gpu.load(view), let canvas = gpu.makeBuffer(bytes: pixels.count) else { exit(1) }
    canvas.contents().copyMemory(from: pixels, byteCount: pixels.count)
    let isDone = gpu.tone(canvas, width: width, height: height, view: table)
    var expected = pixels
    gr_view_run(view, &expected, Int32(width), 0, Int32(height))
    report(isDone && memcmp(expected, canvas.contents(), pixels.count) == 0, "촬영 화면, \(name): C와 같음")
}
exit(failed ? 1 : 0)
