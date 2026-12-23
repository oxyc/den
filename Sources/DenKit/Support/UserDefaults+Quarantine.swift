import Foundation

public extension UserDefaults {
    /// Decode the JSON stored under `key`; nil when nothing is stored.
    ///
    /// Bytes that are stored but no longer decode (a required field added, a type changed) are copied to
    /// `<key>.undecodable` and logged before nil comes back. The caller then starts empty and its next write
    /// replaces the original, so without the copy the data would be gone with no trace of why. Only the
    /// first failure is kept: a later one must not overwrite the evidence.
    func decodeQuarantining<T: Decodable>(_ type: T.Type, forKey key: String,
                                          decoder: JSONDecoder = JSONDecoder()) -> T? {
        guard let data = data(forKey: key) else { return nil }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            let quarantine = key + ".undecodable"
            if object(forKey: quarantine) == nil { set(data, forKey: quarantine) }
            DenLog.shared.error(.app, "stored \(key) no longer decodes; \(data.count) bytes kept as \(quarantine): \(DenLog.errorClass(error))")
            return nil
        }
    }
}
