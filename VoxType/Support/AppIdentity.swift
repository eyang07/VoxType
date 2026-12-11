import Foundation

/// Fixed identity constants. These are deliberately NOT derived from
/// Bundle.main: TCC grants, the Keychain item, and UserDefaults must all
/// survive rebuilds and repackaging, so the values that key them can never
/// depend on whatever bundle happens to be running.
enum AppIdentity {
    static let bundleIdentifier = "com.voxtype.app"
    static let displayName = "VoxType"
    static let loggerSubsystem = "com.voxtype.app"
    static let keychainService = "com.voxtype.app"
    static let keychainAPIKeyAccount = "elevenlabs-api-key"
}
