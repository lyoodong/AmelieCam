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

/// GPU가 쓸 수 있게 페이지 단위로 잡은 자리에서 계산한다.
func inPages(_ bytes: Int, _ body: (UnsafeMutableRawPointer) -> Bool) -> Data? {
    guard let memory = gpu_pages(bytes) else { return nil }
    defer { free(memory) }
    return body(memory) ? Data(bytes: memory, count: bytes) : nil
}

/// 패스를 차례로 돌린다. `usesGPU`면 GPU로 할 수 있는 것은 모두 GPU로 하고, 그런 패스가 몇 개였는지 센다.
var onGPU = 0
func run(_ passes: Int32, usesGPU: Bool, rows: (Int32) -> Int32, steps: (Int32, UnsafeMutablePointer<gpu_step>) -> Int32, c: (Int32, Int32) -> Void) -> Bool {
    for pass in 0..<passes {
        var list = [gpu_step](repeating: gpu_step(), count: Int(GPU_STEP_LIMIT))
        let count = usesGPU ? Int(steps(pass, &list)) : 0
        if count > 0 {
            onGPU += 1
            if !gpu.run(Array(list.prefix(count))) { return false }
        } else {
            c(pass, rows(pass))
        }
    }
    return true
}

let sizes = [(2495, 1871), (1871, 2495), (3564, 2673), (480, 360), (2100, 90), (33, 1025), (3, 200), (1, 1)]
let film = [UInt8](try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
let looks: [(String, OpaquePointer?)] = [("리코의 색", nil), ("인화지", gr_look_create(nil, 0, 1)), ("필름과 인화지", gr_look_create(film, Int32(film.count), 1))]

for (width, height) in sizes {
    // 줄무늬, 잡음, 하얗게 잘린 점, 음수를 넣는다.
    var source = [UInt16](repeating: 0x3C00, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            for c in 0..<3 {
                let value = (x / 37 + y / 41) % 23 == 4 ? 3 : 0.3 + 0.35 * sinf(Float(x * (c + 1)) * 0.02) * cosf(Float(y) * 0.03) + 0.1 * random()
                source[(y * width + x) * 4 + c] = Float16(value).bitPattern
            }
        }
    }

    // 1. 사진의 색, HDF, 입자, 룩
    for (index, look) in looks.enumerated() {
        for hdf in [Float(0), 1] {
            let settings = gr_settings(gain: index == 0 ? 0.7 : 1.99, shoulder: index == 1 ? 0 : 0.3, hdf: hdf, sharpen: -1, grain: index == 0 ? 0 : 0.9, look: look.1)
            func develop(usesGPU: Bool) -> Data? {
                source.withUnsafeBufferPointer { source in
                    inPages(width * height * 4) { result in
                        guard let job = gr_create(source.baseAddress, Int32(width), Int32(height), settings, result.assumingMemoryBound(to: UInt8.self)) else { return false }
                        defer { gr_destroy(job) }
                        return run(gr_pass_count(), usesGPU: usesGPU, rows: { gr_pass_rows(job, $0) }, steps: { gr_gpu(job, $0, $1) }, c: { gr_run(job, $0, 0, $1) })
                    }
                }
            }
            onGPU = 0
            let expected = develop(usesGPU: false), found = develop(usesGPU: true)
            report(expected != nil && expected == found && onGPU == (hdf > 0 ? 9 : 1), "사진의 색 \(width)x\(height), \(look.0), HDF \(Int(hdf)): C와 같음")
        }
    }
}

// 2. 촬영 화면. 아무 색이나 넣어 본다.
let width = 1440, height = 1080
let pixels = (0..<width * height * 4).map { _ in UInt8(random() * 255.99) }
for (name, look) in looks {
    guard let view = gr_view_create(0.83, 0.95, 0.06, look), let table = gpu.load(view), let canvas = gpu.makeBuffer(bytes: pixels.count) else { exit(1) }
    canvas.contents().copyMemory(from: pixels, byteCount: pixels.count)
    let isDone = gpu.tone(canvas, width: width, height: height, view: table)
    var expected = pixels
    gr_view_run(view, &expected, Int32(width), 0, Int32(height))
    report(isDone && memcmp(expected, canvas.contents(), pixels.count) == 0, "촬영 화면, \(name): C와 같음")
}
exit(failed ? 1 : 0)
