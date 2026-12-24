import Foundation

/// .cube 3D LUT 파서. RGB 3개 값을 Core Image가 요구하는 RGBA Float32 배열로 변환한다.
struct CubeLUT {
    enum ParseError: Error {
        case unreadable, unsupportedDomain, invalidSize, invalidValue(line: Int), wrongCount
    }

    let dimension: Int
    let data: Data

    init(url: URL) throws {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw ParseError.unreadable }
        try self.init(text: text)
    }

    init(text: String) throws {
        var size = 0
        var values: [Float] = []

        for (index, rawLine) in text.split(whereSeparator: \.isNewline).enumerated() {
            let fields = rawLine.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first, !first.hasPrefix("#") else { continue }

            switch first {
            case "TITLE":
                continue
            case "LUT_3D_SIZE":
                guard fields.count == 2, let parsed = Int(fields[1]), (2...64).contains(parsed) else {
                    throw ParseError.invalidSize
                }
                size = parsed
                values.reserveCapacity(size * size * size * 4)
            case "DOMAIN_MIN":
                guard fields.dropFirst().allSatisfy({ Float($0) == 0 }) else { throw ParseError.unsupportedDomain }
            case "DOMAIN_MAX":
                guard fields.dropFirst().allSatisfy({ Float($0) == 1 }) else { throw ParseError.unsupportedDomain }
            default:
                let rgb = fields.compactMap { Float($0) }
                guard fields.count == 3, rgb.count == 3 else { throw ParseError.invalidValue(line: index + 1) }
                values.append(contentsOf: rgb)
                values.append(1)
            }
        }

        guard size > 0 else { throw ParseError.invalidSize }
        guard values.count == size * size * size * 4 else { throw ParseError.wrongCount }
        dimension = size
        data = values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
