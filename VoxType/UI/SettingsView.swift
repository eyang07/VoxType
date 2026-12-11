import SwiftUI

/// The one settings window. Everything applies immediately — there is no
/// Save button to forget, except the API key which commits explicitly (it is
/// the one setting whose write can fail).
struct SettingsView: View {
    let settings: AppSettings
    let controller: DictationController

    @State private var apiKeyDraft = ""
    @State private var apiKeyStatus: APIKeyFieldStatus = .unknown
    @State private var soundEnabled = true
    @State private var launchAtLogin = false
    @State private var launchAtLoginError: String?
    @State private var hotkeyName = ""
    @State private var isCapturingHotkey = false
    @State private var hasAccessibility = false
    @State private var hasMicrophone = false

    private let permissionTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    enum APIKeyFieldStatus: Equatable {
        case unknown
        case saved
        case empty
        case unreadable
        case error(String)
    }

    var body: some View {
        Form {
            Section {
                apiKeyRow
                hotkeyRow
            }

            Section {
                Toggle("Play sounds", isOn: $soundEnabled)
                    .onChange(of: soundEnabled) { newValue in
                        settings.soundEnabled = newValue
                    }
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { newValue in
                        guard newValue != settings.launchAtLoginEnabled else {
                            return
                        }
                        if case .failure(let error) = settings.setLaunchAtLogin(newValue) {
                            launchAtLoginError = error.localizedDescription
                            launchAtLogin = settings.launchAtLoginEnabled
                        } else {
                            launchAtLoginError = nil
                        }
                    }
                if let launchAtLoginError {
                    Text(launchAtLoginError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section("Permissions") {
                permissionRow(
                    name: "Accessibility",
                    detail: "for the global hotkey and auto-paste",
                    granted: hasAccessibility,
                    action: Permissions.openAccessibilitySettings
                )
                permissionRow(
                    name: "Microphone",
                    detail: "to hear you",
                    granted: hasMicrophone,
                    action: {
                        if Permissions.microphoneUndetermined {
                            Permissions.requestMicrophoneAccess { _ in }
                        } else {
                            Permissions.openMicrophoneSettings()
                        }
                    }
                )
            }

            Section {
                Text("Hold \(hotkeyName) and speak; release to paste. A quick tap still types the key. Build \(Self.buildDescription)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear(perform: refresh)
        .onReceive(permissionTimer) { _ in
            hasAccessibility = Permissions.hasAccessibilityAccess
            hasMicrophone = Permissions.hasMicrophoneAccess
        }
        .onDisappear {
            if isCapturingHotkey {
                controller.cancelHotkeyCapture()
                isCapturingHotkey = false
            }
        }
    }

    private var apiKeyRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField("ElevenLabs API key", text: $apiKeyDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(saveAPIKey)
                Button("Save Key", action: saveAPIKey)
                    .disabled(apiKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            apiKeyStatusText
                .font(.footnote)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var apiKeyStatusText: some View {
        switch apiKeyStatus {
        case .unknown:
            Text(" ")
        case .saved:
            Text("Key saved in Keychain ✓").foregroundStyle(.secondary)
        case .empty:
            Text("No key saved — get one at elevenlabs.io → API Keys").foregroundStyle(.orange)
        case .unreadable:
            Text("A key exists but cannot be read — re-enter it").foregroundStyle(.red)
        case .error(let message):
            Text(message).foregroundStyle(.red)
        }
    }

    private var hotkeyRow: some View {
        HStack {
            Text("Hotkey")
            Spacer()
            Text(isCapturingHotkey ? "Press a key…" : hotkeyName)
                .font(.body.monospaced())
                .foregroundStyle(isCapturingHotkey ? .orange : .primary)
            Button(isCapturingHotkey ? "Cancel" : "Change…") {
                if isCapturingHotkey {
                    controller.cancelHotkeyCapture()
                    isCapturingHotkey = false
                } else {
                    isCapturingHotkey = true
                    controller.beginHotkeyCapture { keyCode in
                        isCapturingHotkey = false
                        if let keyCode {
                            controller.setHotkey(keyCode)
                        }
                        hotkeyName = controller.hotkeyDisplayName
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func permissionRow(
        name: String,
        detail: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            Circle()
                .fill(granted ? Color.green : Color.red)
                .frame(width: 8, height: 8)
            Text(name)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            if !granted {
                Button("Open System Settings", action: action)
            }
        }
    }

    private func refresh() {
        soundEnabled = settings.soundEnabled
        launchAtLogin = settings.launchAtLoginEnabled
        hotkeyName = controller.hotkeyDisplayName
        hasAccessibility = Permissions.hasAccessibilityAccess
        hasMicrophone = Permissions.hasMicrophoneAccess
        refreshAPIKeyStatus()
    }

    private func refreshAPIKeyStatus() {
        switch settings.readAPIKey() {
        case .present:
            apiKeyStatus = .saved
        case .absent:
            apiKeyStatus = .empty
        case .unreadable:
            apiKeyStatus = .unreadable
        }
    }

    private func saveAPIKey() {
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        // The ElevenLabs dashboard lists key IDs; the real secret starts with
        // "sk_" and is shown only once at creation. A pasted ID would be
        // rejected by the API, so catch it here instead.
        guard trimmed.hasPrefix("sk_") else {
            apiKeyStatus = .error(
                "That looks like a key ID, not the key itself. Real keys start with sk_ — create a new key at elevenlabs.io and copy the sk_… value shown at creation."
            )
            return
        }
        switch settings.saveAPIKey(trimmed) {
        case .success:
            apiKeyDraft = ""
            refreshAPIKeyStatus()
        case .failure(let error):
            apiKeyStatus = .error(error.localizedDescription)
        }
    }

    private static var buildDescription: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(version) (\(build))"
    }
}
