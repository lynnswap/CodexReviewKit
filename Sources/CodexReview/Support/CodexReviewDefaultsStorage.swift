import Foundation

/// The `UserDefaults` methods that preference persistence reads and writes.
///
/// Tests substitute an in-memory storage through this protocol. Writing to a
/// `UserDefaults(suiteName:)` suite leaves its plist in `~/Library/Preferences`
/// even after `removePersistentDomain(forName:)` clears it, and `UserDefaults`
/// must not be subclassed.
package protocol CodexReviewDefaultsStorage: AnyObject {
    func data(forKey defaultName: String) -> Data?
    func string(forKey defaultName: String) -> String?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: CodexReviewDefaultsStorage {}
