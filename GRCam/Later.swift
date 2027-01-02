import Foundation

/// 다른 일을 하는 동안 뒤에서 미리 해 두는 일. `value`는 끝날 때까지 기다린다.
final class Later<Value>: @unchecked Sendable {
    private let group = DispatchGroup()
    private var result: Value!

    init(_ work: @escaping () -> Value) {
        DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in result = work() }
    }

    var value: Value {
        group.wait()
        return result
    }
}

/// 앱 빌드나 iOS가 바뀌면 다시 정하는 값.
enum BuildMemory {
    static func value<Value>(_ key: String) -> Value? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Value])?[environment]
    }

    static func save(_ value: Any, for key: String) { UserDefaults.standard.set([environment: value], forKey: key) }

    private static let environment: String = {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return "\(build), \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }()
}
