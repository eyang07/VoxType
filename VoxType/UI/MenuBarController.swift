import AppKit
import Foundation

/// The menu-bar icon and its (small) menu. The menu is rebuilt each time it
/// opens so permission hints and "Copy Last Transcript" are always current.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    var onOpenSettings: (() -> Void)?
    var onCopyLastTranscript: (() -> Void)?
    /// Queried at menu-open time.
    var hasLastTranscript: (() -> Bool)?

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var currentStatus: DictationStatus = .ready

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.button?.imagePosition = .imageOnly
        menu.delegate = self
        statusItem.menu = menu
        updateStatus(.ready)
    }

    func updateStatus(_ status: DictationStatus) {
        currentStatus = status
        let button = statusItem.button

        switch status {
        case .ready:
            button?.image = symbolImage("mic.fill")
            button?.contentTintColor = nil
            button?.toolTip = AppIdentity.displayName
        case .recording:
            button?.image = symbolImage("waveform")
            button?.contentTintColor = .systemRed
            button?.toolTip = "\(AppIdentity.displayName): Recording"
        case .processing:
            button?.image = symbolImage("ellipsis.circle")
            button?.contentTintColor = .systemOrange
            button?.toolTip = "\(AppIdentity.displayName): Transcribing"
        case .error(let message):
            button?.image = symbolImage("exclamationmark.triangle.fill")
            button?.contentTintColor = .systemRed
            button?.toolTip = "\(AppIdentity.displayName): \(sanitized(message))"
        case .needsAttention(let message):
            button?.image = symbolImage("exclamationmark.triangle.fill")
            button?.contentTintColor = .systemYellow
            button?.toolTip = "\(AppIdentity.displayName): \(sanitized(message))"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusTitle: String
        switch currentStatus {
        case .ready:
            statusTitle = "Ready — hold your hotkey to dictate"
        case .recording:
            statusTitle = "Recording…"
        case .processing:
            statusTitle = "Transcribing…"
        case .error(let message):
            statusTitle = truncate(sanitized(message), to: 80)
        case .needsAttention(let message):
            statusTitle = truncate(sanitized(message), to: 80)
        }
        let statusMenuItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        if !Permissions.hasAccessibilityAccess {
            menu.addItem(actionItem("Grant Accessibility Permission…", #selector(openAccessibility)))
        }
        if !Permissions.hasMicrophoneAccess {
            menu.addItem(actionItem("Grant Microphone Permission…", #selector(openMicrophone)))
        }

        let copyItem = actionItem("Copy Last Transcript", #selector(copyLastTranscript), key: "c")
        copyItem.isEnabled = hasLastTranscript?() == true
        menu.addItem(copyItem)
        menu.addItem(.separator())

        menu.addItem(actionItem("Settings…", #selector(openSettings), key: ","))
        menu.addItem(actionItem("Quit \(AppIdentity.displayName)", #selector(quit), key: "q"))
    }

    private func actionItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func symbolImage(_ systemName: String) -> NSImage? {
        let image = NSImage(systemSymbolName: systemName, accessibilityDescription: AppIdentity.displayName)
        image?.isTemplate = true
        return image
    }

    /// Error text can include raw server responses; strip control characters
    /// and cap length before rendering.
    private func sanitized(_ message: String) -> String {
        let cleaned = message.components(separatedBy: .controlCharacters).joined(separator: " ")
        return truncate(cleaned, to: 300)
    }

    private func truncate(_ message: String, to limit: Int) -> String {
        guard message.count > limit else {
            return message
        }
        return "\(message.prefix(limit - 1))…"
    }

    @objc private func openAccessibility() {
        Permissions.openAccessibilitySettings()
    }

    @objc private func openMicrophone() {
        Permissions.openMicrophoneSettings()
    }

    @objc private func copyLastTranscript() {
        onCopyLastTranscript?()
    }

    @objc private func openSettings() {
        onOpenSettings?()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
