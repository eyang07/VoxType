import Foundation
import OSLog
import Security
import ServiceManagement

enum KeychainError: LocalizedError {
    case readFailed(OSStatus)
    case deleteFailed(OSStatus)
    case updateFailed(OSStatus)
    case addFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .readFailed(let status):
            return "Could not read the API key from Keychain (status \(status))."
        case .deleteFailed(let status):
            return "Could not remove the API key from Keychain (status \(status))."
        case .updateFailed(let status):
            return "Could not update the API key in Keychain (status \(status))."
        case .addFailed(let status):
            return "Could not save the API key in Keychain (status \(status))."
        }
    }
}

/// The result of a Keychain read. Distinguishing "no key saved" from "a key
/// exists but could not be read" matters: the latter must be surfaced as an
/// error, never silently treated as unconfigured.
enum APIKeyState {
    case present(String)
    case absent
    case unreadable(OSStatus)

    var key: String? {
        if case .present(let value) = self {
            return value
        }
        return nil
    }
}

final class AppSettings {
    static let shared = AppSettings()

    private enum DefaultsKey {
        static let hotkeyKeyCode = "hotkeyKeyCode"
        static let soundEnabled = "soundEnabled"
    }

    private let defaults: UserDefaults
    private let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "AppSettings")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            DefaultsKey.hotkeyKeyCode: Int(KeyCodes.grave),
            DefaultsKey.soundEnabled: true
        ])
    }

    var hotkeyKeyCode: UInt16 {
        get { UInt16(exactly: defaults.integer(forKey: DefaultsKey.hotkeyKeyCode)) ?? KeyCodes.grave }
        set { defaults.set(Int(newValue), forKey: DefaultsKey.hotkeyKeyCode) }
    }

    var soundEnabled: Bool {
        get { defaults.bool(forKey: DefaultsKey.soundEnabled) }
        set { defaults.set(newValue, forKey: DefaultsKey.soundEnabled) }
    }

    var launchAtLoginEnabled: Bool {
        switch SMAppService.mainApp.status {
        case .enabled:
            return true
        case .requiresApproval, .notRegistered, .notFound:
            return false
        @unknown default:
            return false
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) -> Result<Void, Error> {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return .success(())
        } catch {
            logger.error("Launch-at-login change failed: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    // MARK: - API key (Keychain)

    func readAPIKey() -> APIKeyState {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .absent
        }
        guard status == errSecSuccess else {
            logger.error("Keychain read failed with status \(status, privacy: .public)")
            return .unreadable(status)
        }
        guard let data = result as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            logger.error("Keychain item present but its payload could not be decoded")
            return .unreadable(errSecDecode)
        }
        return .present(key)
    }

    func saveAPIKey(_ apiKey: String?) -> Result<Void, KeychainError> {
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query = keychainQuery()

        if trimmed.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound {
                return .success(())
            }
            logger.error("Keychain delete failed with status \(status, privacy: .public)")
            return .failure(.deleteFailed(status))
        }

        let data = Data(trimmed.utf8)
        let status = SecItemCopyMatching(query as CFDictionary, nil)

        if status == errSecSuccess {
            let attributes = [kSecValueData as String: data] as CFDictionary
            let updateStatus = SecItemUpdate(query as CFDictionary, attributes)
            if updateStatus == errSecSuccess {
                return .success(())
            }
            logger.error("Keychain update failed with status \(updateStatus, privacy: .public)")
            return .failure(.updateFailed(updateStatus))
        } else if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return .success(())
            }
            logger.error("Keychain add failed with status \(addStatus, privacy: .public)")
            return .failure(.addFailed(addStatus))
        } else {
            logger.error("Keychain pre-write read failed with status \(status, privacy: .public)")
            return .failure(.readFailed(status))
        }
    }

    private func keychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AppIdentity.keychainService,
            kSecAttrAccount as String: AppIdentity.keychainAPIKeyAccount
        ]
    }
}
