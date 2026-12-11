import AppKit
import ApplicationServices
import Foundation

struct PasteTarget: Equatable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let localizedName: String?

    var displayName: String {
        localizedName ?? bundleIdentifier ?? "PID \(processIdentifier)"
    }

    var isCurrentApp: Bool {
        bundleIdentifier == AppIdentity.bundleIdentifier || processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    static func current() -> PasteTarget? {
        focusedApplicationTarget() ?? frontmostApplicationTarget()
    }

    private static func focusedApplicationTarget() -> PasteTarget? {
        let systemWideElement = AXUIElementCreateSystemWide()
        // Bound the AX round-trip so a beachballing focused app cannot stall
        // the main thread for seconds.
        AXUIElementSetMessagingTimeout(systemWideElement, 0.25)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            systemWideElement,
            kAXFocusedApplicationAttribute as CFString,
            &value
        )

        guard result == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }

        let appElement = value as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(appElement, &pid) == .success, pid > 0 else {
            return nil
        }

        if let app = NSRunningApplication(processIdentifier: pid) {
            return PasteTarget(
                processIdentifier: pid,
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName
            )
        }
        return PasteTarget(processIdentifier: pid, bundleIdentifier: nil, localizedName: nil)
    }

    private static func frontmostApplicationTarget() -> PasteTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return PasteTarget(
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier,
            localizedName: app.localizedName
        )
    }
}
