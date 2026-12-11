import Foundation

enum KeyCodes {
    static let grave: UInt16 = 50
    static let fnDictation: UInt16 = 63
    static let escape: UInt16 = 53
    static let v: UInt16 = 9

    /// Pure modifier keys (Shift, Cmd, Opt, Ctrl, Caps) cannot be a trigger;
    /// Fn (63) is the one modifier we support via flagsChanged normalization.
    static let modifierKeys: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62]

    /// Keys that produce characters or edit text. A trigger from this set is
    /// swallowed globally, so a quick tap must re-post the keystroke to keep
    /// normal typing working.
    static let typingKeys: Set<UInt16> = [
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17,
        18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32,
        33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
        48, 49, 50, 51, 115, 116, 117, 119, 121, 123, 124, 125, 126
    ]

    static func isTypingKey(_ keyCode: UInt16) -> Bool {
        typingKeys.contains(keyCode)
    }

    static func isSupportedTriggerKey(_ keyCode: UInt16) -> Bool {
        keyCode == fnDictation || !modifierKeys.contains(keyCode)
    }

    static func displayName(for keyCode: UInt16) -> String {
        namedKeys[keyCode] ?? "Key \(keyCode)"
    }

    private static let namedKeys: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
        8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
        23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
        30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 36: "Return",
        37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",",
        44: "/", 45: "N", 46: "M", 47: ".", 48: "Tab", 49: "Space",
        50: "`", 51: "Delete", 53: "Escape", 63: "Fn",
        96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
        103: "F11", 105: "F13", 106: "F16", 107: "F14", 109: "F10",
        111: "F12", 113: "F15", 114: "Insert", 115: "Home", 116: "Page Up",
        117: "Forward Delete", 118: "F4", 119: "End", 120: "F2",
        121: "Page Down", 122: "F1", 123: "Left Arrow", 124: "Right Arrow",
        125: "Down Arrow", 126: "Up Arrow"
    ]
}
