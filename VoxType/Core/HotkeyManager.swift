import AppKit
import ApplicationServices
import Foundation
import OSLog

/// Global push-to-talk hotkey via a CGEventTap, with tap-vs-hold
/// discrimination so a typing key (like `) can be the trigger:
///
/// - key down            → tentative hold begins (capture starts silently)
/// - released < 0.25 s   → it was a tap: recording is cancelled and the
///                         keystroke is re-posted so normal typing works
/// - held ≥ 0.25 s       → it is dictation: confirmed, sound + HUD appear,
///                         release stops and transcribes
///
/// Trigger events with Cmd/Ctrl/Opt/Shift pass through untouched (Cmd+`
/// keeps cycling windows). All callbacks fire on the main thread.
final class HotkeyManager {
    var onHoldBegan: (() -> Void)?
    var onHoldConfirmed: (() -> Void)?
    var onTapCancelled: (() -> Void)?
    var onHoldEnded: (() -> Void)?
    /// Reports tap health transitions (false = hotkey dead, e.g. permission
    /// revoked or the tap could not be re-enabled).
    var onHealthChanged: ((Bool) -> Void)?

    private static let tapThreshold: TimeInterval = 0.25
    /// Marks self-posted events so the tap passes them through instead of
    /// re-triggering on its own re-posted keystrokes.
    private static let syntheticEventMarker: Int64 = 0x564F_5854 // "VOXT"

    private let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "HotkeyManager")
    private let stateLock = NSLock()
    private var _triggerKeyCode: UInt16
    /// True between trigger keyDown and keyUp. Read/written on the tap
    /// thread; also read on main under the lock.
    private var _holdActive = false
    /// Non-nil while Settings is capturing a new hotkey. Guarded by stateLock.
    private var _captureCompletion: ((UInt16?) -> Void)?

    // Main-thread state.
    private var holdConfirmed = false
    private var thresholdWorkItem: DispatchWorkItem?
    private var healthTimer: Timer?
    private var lastReportedHealth: Bool?

    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?

    var triggerKeyCode: UInt16 {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _triggerKeyCode
        }
        set {
            stateLock.lock()
            _triggerKeyCode = newValue
            stateLock.unlock()
        }
    }

    var isInstalled: Bool {
        guard let eventTap else {
            return false
        }
        return CFMachPortIsValid(eventTap) && CGEvent.tapIsEnabled(tap: eventTap)
    }

    init(triggerKeyCode: UInt16) {
        _triggerKeyCode = triggerKeyCode
    }

    deinit {
        // teardown() is main-thread-affine; deinit off-main would be a
        // programming error, but the manager lives for the app's lifetime.
        thresholdWorkItem?.cancel()
        healthTimer?.invalidate()
    }

    // MARK: - Install / teardown (main thread)

    @discardableResult
    func setup() -> Bool {
        teardown()

        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.tapDisabledByTimeout.rawValue)
            | (1 << CGEventType.tapDisabledByUserInput.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            return manager.handleEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            logger.error("CGEvent.tapCreate failed — Accessibility permission is likely missing")
            startHealthTimer()
            reportHealth(false)
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            startHealthTimer()
            reportHealth(false)
            return false
        }

        // Service the tap on a dedicated thread. An active tap on the main
        // run loop stalls keyboard input system-wide whenever the main
        // thread blocks (AX calls, file I/O), until the WindowServer
        // force-disables the tap and drops our trigger keyUp with it.
        let ready = DispatchSemaphore(value: 0)
        var capturedRunLoop: CFRunLoop?
        let thread = Thread {
            capturedRunLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "\(AppIdentity.bundleIdentifier).event-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()

        tapRunLoop = capturedRunLoop
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapSource = source

        startHealthTimer()
        reportHealth(true)
        return true
    }

    func teardown() {
        healthTimer?.invalidate()
        healthTimer = nil
        thresholdWorkItem?.cancel()
        thresholdWorkItem = nil
        holdConfirmed = false

        if let source = eventTapSource {
            if let tapRunLoop {
                CFRunLoopRemoveSource(tapRunLoop, source, .commonModes)
            }
            eventTapSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let tapRunLoop {
            CFRunLoopStop(tapRunLoop)
            self.tapRunLoop = nil
        }

        stateLock.lock()
        _holdActive = false
        _captureCompletion = nil
        stateLock.unlock()
    }

    /// Clears hold state after the dictation pipeline resets, so a dropped
    /// keyUp can never leave push-to-talk stuck in the pressed state.
    func resetHoldState() {
        thresholdWorkItem?.cancel()
        thresholdWorkItem = nil
        holdConfirmed = false
        stateLock.lock()
        _holdActive = false
        stateLock.unlock()
    }

    // MARK: - Hotkey capture (for Settings)

    /// Grabs the next non-modifier key press (or Fn) globally and reports it
    /// without triggering dictation. Escape cancels (completion gets nil).
    func captureNextKey(_ completion: @escaping (UInt16?) -> Void) {
        stateLock.lock()
        _captureCompletion = completion
        stateLock.unlock()
    }

    func cancelKeyCapture() {
        stateLock.lock()
        let pending = _captureCompletion
        _captureCompletion = nil
        stateLock.unlock()
        if let pending {
            DispatchQueue.main.async {
                pending(nil)
            }
        }
    }

    // MARK: - Event handling (tap thread)

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Pass through our own re-posted keystrokes.
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMarker {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))

        stateLock.lock()
        let trigger = _triggerKeyCode
        let capturing = _captureCompletion != nil
        let holdActive = _holdActive
        stateLock.unlock()

        if capturing {
            return handleCaptureEvent(type: type, event: event, keyCode: keyCode)
        }

        guard keyCode == trigger else {
            return Unmanaged.passUnretained(event)
        }

        let normalizedType = normalizedType(for: type, event: event, keyCode: keyCode)

        // Trigger + modifier is a shortcut (Cmd+` cycles windows) — leave it
        // alone. Exception: while a hold is active we must always honor the
        // keyUp, or a modifier pressed mid-hold would strand the recording.
        if hasSignificantModifiers(event), !(holdActive && normalizedType == .keyUp) {
            return Unmanaged.passUnretained(event)
        }

        switch normalizedType {
        case .keyDown:
            let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if isAutorepeat || holdActive {
                return nil
            }
            stateLock.lock()
            _holdActive = true
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.beginHold()
            }
            return nil

        case .keyUp:
            guard holdActive else {
                return Unmanaged.passUnretained(event)
            }
            stateLock.lock()
            _holdActive = false
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.endHold()
            }
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleCaptureEvent(type: CGEventType, event: CGEvent, keyCode: UInt16) -> Unmanaged<CGEvent>? {
        let normalizedType = normalizedType(for: type, event: event, keyCode: keyCode)
        guard normalizedType == .keyDown else {
            // Swallow the paired keyUp of a captured key; pass other events.
            return keyCode == KeyCodes.fnDictation || KeyCodes.isSupportedTriggerKey(keyCode)
                ? nil
                : Unmanaged.passUnretained(event)
        }

        if keyCode == KeyCodes.escape {
            finishCapture(with: nil)
            return nil
        }
        guard KeyCodes.isSupportedTriggerKey(keyCode) else {
            return Unmanaged.passUnretained(event)
        }
        finishCapture(with: keyCode)
        return nil
    }

    private func finishCapture(with keyCode: UInt16?) {
        stateLock.lock()
        let completion = _captureCompletion
        _captureCompletion = nil
        stateLock.unlock()
        guard let completion else {
            return
        }
        DispatchQueue.main.async {
            completion(keyCode)
        }
    }

    // MARK: - Tap-vs-hold (main thread)

    private func beginHold() {
        holdConfirmed = false
        onHoldBegan?()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else {
                return
            }
            self.holdConfirmed = true
            self.onHoldConfirmed?()
        }
        thresholdWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tapThreshold, execute: workItem)
    }

    private func endHold() {
        thresholdWorkItem?.cancel()
        thresholdWorkItem = nil

        if holdConfirmed {
            holdConfirmed = false
            onHoldEnded?()
        } else {
            onTapCancelled?()
            repostTriggerKey()
        }
    }

    /// A quick tap of a typing-key trigger re-posts the keystroke so the
    /// character still types. Non-typing triggers (Fn, F-keys) have nothing
    /// to re-post.
    private func repostTriggerKey() {
        let keyCode = triggerKeyCode
        guard KeyCodes.isTypingKey(keyCode) else {
            return
        }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        keyDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    // MARK: - Helpers

    private func hasSignificantModifiers(_ event: CGEvent) -> Bool {
        !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
    }

    /// Fn produces flagsChanged, not keyDown/keyUp; normalize so Fn can be a
    /// hold-to-talk trigger like any other key.
    private func normalizedType(for type: CGEventType, event: CGEvent, keyCode: UInt16) -> CGEventType {
        if type == .flagsChanged, keyCode == KeyCodes.fnDictation {
            return event.flags.contains(.maskSecondaryFn) ? .keyDown : .keyUp
        }
        return type
    }

    // MARK: - Health check (main thread)

    /// macOS can silently disable a tap (timeout, TCC revocation after a
    /// re-sign). Poll cheaply and self-heal; report unrecoverable states so
    /// the menu bar can say "hotkey inactive" instead of lying with "Ready".
    private func startHealthTimer() {
        healthTimer?.invalidate()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    private func checkHealth() {
        guard Permissions.hasAccessibilityAccess else {
            reportHealth(false)
            return
        }

        guard let eventTap, CFMachPortIsValid(eventTap) else {
            // Tap missing or dead — try a full reinstall now that
            // Accessibility is granted.
            logger.info("Event tap missing/invalid; reinstalling")
            setup()
            return
        }

        if !CGEvent.tapIsEnabled(tap: eventTap) {
            logger.warning("Event tap was disabled; re-enabling")
            CGEvent.tapEnable(tap: eventTap, enable: true)
            if !CGEvent.tapIsEnabled(tap: eventTap) {
                reportHealth(false)
                return
            }
        }
        reportHealth(true)
    }

    private func reportHealth(_ healthy: Bool) {
        guard lastReportedHealth != healthy else {
            return
        }
        lastReportedHealth = healthy
        onHealthChanged?(healthy)
    }
}
