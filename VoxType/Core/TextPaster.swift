import AppKit
import Foundation
import OSLog

enum PasteResult: Equatable {
    case pasted
    /// The transcript could not (or should not) be auto-pasted; it has been
    /// left on the clipboard so ⌘V recovers it. The string says why.
    case leftOnClipboard(String)
}

/// Delivers a transcript into the frontmost app by writing it to the
/// pasteboard and synthesizing ⌘V, then restoring the user's clipboard.
/// Every failure path leaves the transcript ON the clipboard — a dictation
/// is never silently destroyed.
@MainActor
final class TextPaster {
    /// Marks our own payload so clipboard managers skip it and so a
    /// back-to-back paste can recognize that the pasteboard still holds a
    /// transcript (not the user's clipboard) and must not snapshot it.
    private static let markerType = NSPasteboard.PasteboardType("\(AppIdentity.bundleIdentifier).transcript")
    /// http://nspasteboard.org — honored by Maccy, Paste, Alfred, etc.
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "TextPaster")

    /// The user-clipboard string whose restore is still pending. Only plain
    /// text is snapshotted: resolving lazy/promised pasteboard data (Finder
    /// file copies, Office) can beachball the main thread, so non-text
    /// clipboards are not restored — the transcript simply stays behind.
    private var pendingRestoreString: String?
    private var hadRestorableClipboard = false

    func deliver(_ text: String, to target: PasteTarget?, completion: @escaping (PasteResult) -> Void) {
        let payload = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else {
            completion(.leftOnClipboard("The transcript was empty."))
            return
        }

        let pasteboard = NSPasteboard.general

        // Snapshot (or inherit) the user's clipboard before overwriting it.
        if pasteboard.types?.contains(Self.markerType) != true {
            pendingRestoreString = pasteboard.string(forType: .string)
            hadRestorableClipboard = pendingRestoreString != nil
        }
        // else: the pasteboard still holds a previous transcript whose
        // restore hasn't fired; keep the existing snapshot.

        guard writePayload(payload, to: pasteboard) else {
            completion(.leftOnClipboard("Could not write to the clipboard."))
            return
        }
        let payloadChangeCount = pasteboard.changeCount

        // CGEvent.post silently no-ops without Accessibility — check first so
        // a stale permission reads as an explicit failure, not a fake success.
        guard Permissions.hasAccessibilityAccess else {
            completion(.leftOnClipboard("Accessibility permission is missing — press ⌘V to paste."))
            return
        }
        guard self.isTargetSelf(target) == false else {
            completion(.leftOnClipboard("\(AppIdentity.displayName) was the focused app."))
            return
        }
        guard self.isTargetCurrent(target) else {
            let actual = PasteTarget.current()?.displayName ?? "another app"
            completion(.leftOnClipboard("Focus moved to \(actual) — press ⌘V to paste."))
            return
        }

        // Give the pasteboard write a beat to settle before ⌘V.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard self.isTargetCurrent(target) else {
                let actual = PasteTarget.current()?.displayName ?? "another app"
                completion(.leftOnClipboard("Focus moved to \(actual) — press ⌘V to paste."))
                return
            }
            guard self.simulatePasteCommand() else {
                completion(.leftOnClipboard("Could not send the paste command — press ⌘V to paste."))
                return
            }

            // Restore the user's clipboard once the target app has had time
            // to read the transcript.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                defer { completion(.pasted) }
                guard pasteboard.changeCount == payloadChangeCount else {
                    // Someone else (or a newer paste) owns the pasteboard.
                    self.pendingRestoreString = nil
                    return
                }
                guard self.hadRestorableClipboard, let restore = self.pendingRestoreString else {
                    return
                }
                pasteboard.clearContents()
                pasteboard.setString(restore, forType: .string)
                self.pendingRestoreString = nil
                self.hadRestorableClipboard = false
            }
        }
    }

    /// Plain clipboard write for "Copy Last Transcript" and failure recovery.
    func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pendingRestoreString = nil
        hadRestorableClipboard = false
    }

    private func writePayload(_ payload: String, to pasteboard: NSPasteboard) -> Bool {
        let item = NSPasteboardItem()
        item.setString(payload, forType: .string)
        item.setData(Data(), forType: Self.markerType)
        item.setData(Data(), forType: Self.transientType)
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    private func isTargetSelf(_ target: PasteTarget?) -> Bool {
        target?.isCurrentApp == true
    }

    private func isTargetCurrent(_ target: PasteTarget?) -> Bool {
        guard let target else {
            return true
        }
        return PasteTarget.current() == target
    }

    private func simulatePasteCommand() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: KeyCodes.v, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: KeyCodes.v, keyDown: false) else {
            return false
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
