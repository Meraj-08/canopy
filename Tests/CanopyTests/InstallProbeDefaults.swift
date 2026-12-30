import Foundation

/// Volatile profile shared by the standalone installer probe and the main-actor journey tests.
final class InstallProbeDefaults: UserDefaults, @unchecked Sendable {
    var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { values[key] }
    override func dictionaryRepresentation() -> [String: Any] { values }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func double(forKey key: String) -> Double { values[key] as? Double ?? 0 }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values.removeValue(forKey: key) }
}
