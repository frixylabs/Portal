import UIKit

/// macOS virtual key codes (Carbon kVK_*) and mappings from iOS input.
enum MacKey {
    static let returnKey: UInt16 = 36, tab: UInt16 = 48, space: UInt16 = 49, delete: UInt16 = 51, escape: UInt16 = 53
    static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
    static let forwardDelete: UInt16 = 117, home: UInt16 = 115, end: UInt16 = 119, pageUp: UInt16 = 116, pageDown: UInt16 = 121
    static let missionControl: UInt16 = 160

    // CGEventFlags bits
    static let shiftFlag: UInt64 = 0x20000, controlFlag: UInt64 = 0x40000, optionFlag: UInt64 = 0x80000, commandFlag: UInt64 = 0x100000

    /// US-ANSI layout: character → key code, for shortcuts like ⌘C typed on the soft keyboard.
    static let forCharacter: [Character: UInt16] = {
        let letters = "asdfhgzxcv bqweryt123465=97-80]ou[ip lj'k;\\,/nm."
        var m: [Character: UInt16] = [:]
        for (i, ch) in letters.enumerated() where ch != " " { m[ch] = UInt16(i) }
        m["`"] = 50; m[" "] = space
        // Hebrew and Arabic letters on the same physical keys, so ⌘ + ב is ⌘C.
        let hebrew: [Character: Character] = ["ש": "a", "נ": "b", "ב": "c", "ג": "d", "ק": "e", "כ": "f", "ע": "g", "י": "h", "ן": "i",
                                             "ח": "j", "ל": "k", "ך": "l", "צ": "m", "מ": "n", "ם": "o", "פ": "p", "ר": "r", "ד": "s",
                                             "א": "t", "ו": "u", "ה": "v", "ס": "x", "ט": "y", "ז": "z"]
        let arabic: [Character: Character] = ["ش": "a", "ؤ": "c", "ي": "d", "ث": "e", "ب": "f", "ل": "g", "ا": "h", "ه": "i", "ت": "j",
                                             "ن": "k", "م": "l", "ة": "m", "ى": "n", "خ": "o", "ح": "p", "ض": "q", "ق": "r", "س": "s",
                                             "ف": "t", "ع": "u", "ر": "v", "ص": "w", "ء": "x", "غ": "y", "ئ": "z"]
        for (ch, latin) in hebrew.merging(arabic, uniquingKeysWith: { a, _ in a }) { m[ch] = m[latin] }
        return m
    }()

    static func flags(_ m: UIKeyModifierFlags) -> UInt64 {
        var f: UInt64 = 0
        if m.contains(.shift) || m.contains(.alphaShift) { f |= shiftFlag }
        if m.contains(.control) { f |= controlFlag }
        if m.contains(.alternate) { f |= optionFlag }
        if m.contains(.command) { f |= commandFlag }
        return f
    }

    /// Hardware keyboard (HID usage) → macOS key code.
    static func forHID(_ u: UIKeyboardHIDUsage) -> UInt16? {
        let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6] // a…z
        let digits: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29] // 1…9, 0
        let r = u.rawValue
        if (4...29).contains(r) { return letters[r - 4] }
        if (30...39).contains(r) { return digits[r - 30] }
        let fkeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111] // F1…F12
        if (58...69).contains(r) { return fkeys[r - 58] }
        switch u {
        case .keyboardReturnOrEnter: return returnKey
        case .keyboardEscape: return escape
        case .keyboardDeleteOrBackspace: return delete
        case .keyboardTab: return tab
        case .keyboardSpacebar: return space
        case .keyboardHyphen: return 27
        case .keyboardEqualSign: return 24
        case .keyboardOpenBracket: return 33
        case .keyboardCloseBracket: return 30
        case .keyboardBackslash: return 42
        case .keyboardSemicolon: return 41
        case .keyboardQuote: return 39
        case .keyboardGraveAccentAndTilde: return 50
        case .keyboardComma: return 43
        case .keyboardPeriod: return 47
        case .keyboardSlash: return 44
        case .keyboardCapsLock: return 57
        case .keyboardRightArrow: return right
        case .keyboardLeftArrow: return left
        case .keyboardDownArrow: return down
        case .keyboardUpArrow: return up
        case .keyboardDeleteForward: return forwardDelete
        case .keyboardHome: return home
        case .keyboardEnd: return end
        case .keyboardPageUp: return pageUp
        case .keyboardPageDown: return pageDown
        case .keyboardLeftShift: return 56
        case .keyboardRightShift: return 60
        case .keyboardLeftControl: return 59
        case .keyboardRightControl: return 62
        case .keyboardLeftAlt: return 58
        case .keyboardRightAlt: return 61
        case .keyboardLeftGUI: return 55
        case .keyboardRightGUI: return 54
        default: return nil
        }
    }
}
