import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = AppSettings.shared
    private var controller: DictationController!
    private var menuBar: MenuBarController!
    private var settingsWindowController: NSWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        terminateOtherInstances()

        controller = DictationController(settings: settings)
        menuBar = MenuBarController()

        controller.onStatusChanged = { [weak self] status in
            self?.menuBar.updateStatus(status)
        }
        controller.onOpenSettingsRequested = { [weak self] in
            self?.openSettingsWindow()
        }
        menuBar.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }
        menuBar.onCopyLastTranscript = { [weak self] in
            self?.controller.copyLastTranscript()
        }
        menuBar.hasLastTranscript = { [weak self] in
            self?.controller.lastTranscript != nil
        }

        controller.start()

        if case .absent = settings.readAPIKey() {
            openSettingsWindow()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Settings window

    private func openSettingsWindow() {
        if let windowController = settingsWindowController {
            windowController.showWindow(nil)
            windowController.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = SettingsView(settings: settings, controller: controller)
        let hostingController = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "\(AppIdentity.displayName) Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()

        let windowController = NSWindowController(window: window)
        settingsWindowController = windowController

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            // Drop the controller so the next open builds a fresh view with
            // current values — a buried stale window can never reappear.
            Task { @MainActor in
                self?.settingsWindowController = nil
            }
        }

        windowController.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Single instance

    /// The most recently launched build wins: older running copies (stale
    /// login items, previous `make install` launches) are asked to quit so
    /// two instances can never fight over the event tap.
    private func terminateOtherInstances() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentity.bundleIdentifier)
            .filter { $0.processIdentifier != myPID }

        for app in others {
            app.terminate()
        }
        guard !others.isEmpty else {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            for app in others where !app.isTerminated {
                app.forceTerminate()
            }
        }
    }
}
