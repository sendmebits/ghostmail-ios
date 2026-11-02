import Foundation
import Security

/// Outcome of a keychain read. Distinguishes "the item isn't there" from
/// "the keychain can't be read right now" (e.g. device locked, or before the
/// first unlock after boot), which callers must not treat as missing data.
enum KeychainReadResult {
    case found(Data)
    case notFound
    case unavailable(OSStatus)

    var data: Data? {
        if case .found(let data) = self { return data }
        return nil
    }

    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}

final class KeychainHelper {
    static let shared = KeychainHelper()
    private init() {}

    /// Default accessibility used for all items written through this helper.
    /// `…ThisDeviceOnly` ensures items are NOT carried over in encrypted iCloud
    /// or device-to-device backups: tokens stay on the device they were entered
    /// on. This matches the privacy promise in README/SECURITY that secrets are
    /// kept only on the local device.
    ///
    /// `AfterFirstUnlock` (rather than `WhenUnlocked`) is deliberate: the app is
    /// woken in the background by CloudKit silent pushes, often while the device
    /// is locked. Under `WhenUnlocked` those reads fail with
    /// `errSecInteractionNotAllowed`, which previously looked like "no token" and
    /// logged the user out. Items remain unreadable until the first unlock after
    /// boot.
    private static let accessibility: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    // MARK: - Public API (with error handling)

    /// Save data to Keychain with proper error handling
    /// - Returns: true on success, false on failure
    @discardableResult
    func save(_ data: Data, service: String, account: String) -> Bool {
        let query = [
            kSecValueData: data,
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrAccessible: Self.accessibility
        ] as [CFString: Any]

        let status = SecItemAdd(query as CFDictionary, nil)

        if status == errSecSuccess {
            return true
        } else if status == errSecDuplicateItem {
            // Item already exists. Update its data and (importantly) re-assert the
            // stricter accessibility attribute, in case it was previously written
            // with a less restrictive one (e.g. `kSecAttrAccessibleWhenUnlocked`).
            let searchQuery = [
                kSecAttrService: service,
                kSecAttrAccount: account,
                kSecClass: kSecClassGenericPassword
            ] as [CFString: Any]

            let attributesToUpdate = [
                kSecValueData: data,
                kSecAttrAccessible: Self.accessibility
            ] as [CFString: Any]

            let updateStatus = SecItemUpdate(searchQuery as CFDictionary, attributesToUpdate as CFDictionary)

            if updateStatus != errSecSuccess {
                #if DEBUG
                print("[Keychain] Failed to update item: OSStatus \(updateStatus)")
                #endif
                return false
            }
            return true
        } else {
            #if DEBUG
            print("[Keychain] Failed to save item: OSStatus \(status)")
            #endif
            return false
        }
    }

    /// Read an item, reporting *why* nothing was returned.
    /// - `.found`: the item exists and its data was read.
    /// - `.notFound`: the keychain was readable and the item genuinely isn't there.
    /// - `.unavailable`: the read failed for another reason (most commonly
    ///   `errSecInteractionNotAllowed` while the device is locked). The item may
    ///   well exist, so callers must not treat this as "missing".
    func readResult(service: String, account: String) -> KeychainReadResult {
        let query = [
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecClass: kSecClassGenericPassword,
            kSecReturnData: true
        ] as [CFString: Any]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            if let data = result as? Data {
                return .found(data)
            }
            return .unavailable(errSecDecode)
        case errSecItemNotFound:
            return .notFound
        default:
            #if DEBUG
            print("[Keychain] Failed to read item: OSStatus \(status)")
            #endif
            return .unavailable(status)
        }
    }

    /// Convenience wrapper that collapses every non-success outcome to `nil`.
    /// Use `readResult` where "locked" and "missing" must be told apart.
    func read(service: String, account: String) -> Data? {
        readResult(service: service, account: account).data
    }

    /// Delete item from Keychain
    /// - Returns: true on success or if item didn't exist, false on failure
    @discardableResult
    func delete(service: String, account: String) -> Bool {
        let query = [
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecClass: kSecClassGenericPassword
        ] as [CFString: Any]

        let status = SecItemDelete(query as CFDictionary)

        if status == errSecSuccess || status == errSecItemNotFound {
            return true
        } else {
            #if DEBUG
            print("[Keychain] Failed to delete item: OSStatus \(status)")
            #endif
            return false
        }
    }

    // MARK: - String Helpers

    @discardableResult
    func save(_ string: String, service: String, account: String) -> Bool {
        guard let data = string.data(using: .utf8) else {
            #if DEBUG
            print("[Keychain] Failed to convert string to data")
            #endif
            return false
        }
        return save(data, service: service, account: account)
    }

    func readString(service: String, account: String) -> String? {
        if let data = read(service: service, account: account) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    /// String variant of `readResult`. A found item whose bytes aren't valid
    /// UTF-8 is reported as `.unavailable(errSecDecode)` rather than `.notFound`,
    /// so a corrupt value never triggers a "credentials missing" reset.
    func readStringResult(service: String, account: String) -> (value: String?, unavailable: Bool) {
        switch readResult(service: service, account: account) {
        case .found(let data):
            if let string = String(data: data, encoding: .utf8) {
                return (string, false)
            }
            return (nil, true)
        case .notFound:
            return (nil, false)
        case .unavailable:
            return (nil, true)
        }
    }

    // MARK: - Migration

    /// Re-saves any existing items at the helper's current accessibility level
    /// (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
    ///
    /// Items keep the accessibility attribute they were written with until they
    /// are updated. Reading + saving each known item triggers the
    /// `errSecDuplicateItem` branch in `save(...)`, which applies the current
    /// accessibility level via `SecItemUpdate`.
    ///
    /// Idempotent: safe to call repeatedly. Items that don't exist are skipped.
    ///
    /// - Returns: `true` if every existing item was re-saved, `false` if any item
    ///   couldn't be read (e.g. device locked) or saved. Callers should only
    ///   record the migration as done on `true`, and retry on a later launch
    ///   otherwise.
    @discardableResult
    func migrateAccessibilityToThisDeviceOnly(service: String, accounts: [String]) -> Bool {
        var allSucceeded = true
        for account in accounts {
            switch readResult(service: service, account: account) {
            case .notFound:
                continue
            case .unavailable:
                allSucceeded = false
            case .found(let data):
                if !save(data, service: service, account: account) {
                    allSucceeded = false
                }
            }
        }
        return allSucceeded
    }
}
