import AppKit
import CoreGraphics

/// A modifier key used on its own as a shortcut, such as right Command or Option.
struct ModKey: Equatable {
    /// Hardware key codes that count as this key (two codes means "either side").
    let codes: [Int64]

    static let rightCommand = ModKey(codes: [54])
    static let anyOption = ModKey(codes: [58, 61])

    private static let names: [Int64: String] = [
        54: "Right ⌘", 55: "Left ⌘",
        58: "Left ⌥", 61: "Right ⌥",
        59: "Left ⌃", 62: "Right ⌃",
        63: "fn",
    ]

    init(codes: [Int64]) { self.codes = codes }

    /// A key the user just pressed in the shortcut recorder. Nil for keys that are
    /// not usable as a lone shortcut (Shift, Caps Lock, ordinary keys).
    init?(recorded code: Int64) {
        guard Self.names[code] != nil else { return nil }
        codes = [code]
    }

    var label: String {
        if self == .anyOption { return "⌥ Option" }
        return codes.first.flatMap { Self.names[$0] } ?? "Unknown"
    }

    /// The modifier flag that is set while this key is held.
    var flag: CGEventFlags {
        switch codes.first {
        case 54, 55: return .maskCommand
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        default: return .maskSecondaryFn
        }
    }

    func overlaps(_ other: ModKey) -> Bool { !Set(codes).isDisjoint(with: other.codes) }
}

enum Settings {
    private static let defaults = UserDefaults.standard

    static var readKey: ModKey {
        get { key("readKeyCodes") ?? .rightCommand }
        set { defaults.set(newValue.codes.map(Int.init), forKey: "readKeyCodes") }
    }
    static var dictationKey: ModKey {
        get { key("dictationKeyCodes") ?? .anyOption }
        set { defaults.set(newValue.codes.map(Int.init), forKey: "dictationKeyCodes") }
    }
    static var dictationOn: Bool {
        get { !defaults.bool(forKey: "dictationOff") }
        set { defaults.set(!newValue, forKey: "dictationOff") }
    }
    /// Speak a short summary when another program hands Oha a finished reply.
    static var announceOn: Bool {
        get { defaults.bool(forKey: "announceOn") }
        set { defaults.set(newValue, forKey: "announceOn") }
    }
    /// Read a summary instead of the full text when a selection is long.
    static var summariseSelections: Bool {
        get { defaults.bool(forKey: "summariseSelections") }
        set { defaults.set(newValue, forKey: "summariseSelections") }
    }
    /// Selections longer than this many characters (about 40 seconds of speech) are summarised.
    static let longSelection = 600
    static var setupDone: Bool {
        get { defaults.bool(forKey: "setupDone") }
        set { defaults.set(newValue, forKey: "setupDone") }
    }

    private static func key(_ name: String) -> ModKey? {
        guard let codes = defaults.array(forKey: name) as? [Int], !codes.isEmpty else { return nil }
        return ModKey(codes: codes.map(Int64.init))
    }
}

/// Best-effort warnings about other software that may react to the same keys.
/// macOS has no registry of which app watches which modifier key, so this can only
/// recognise well-known dictation apps by name and macOS's own Dictation setting.
enum Conflicts {
    private static let knownDictationApps: Set<String> = [
        "hex", "superwhisper", "wispr flow", "macwhisper", "voiceink",
        "aqua voice", "willow", "handy", "typeless", "spokenly",
    ]

    /// Names of running apps known to offer push-to-talk dictation.
    static func runningDictationApps() -> [String] {
        NSWorkspace.shared.runningApplications
            .compactMap(\.localizedName)
            .filter { knownDictationApps.contains($0.lowercased()) }
            .sorted()
    }

    /// Whether macOS's built-in Dictation is switched on (its shortcut is set in Keyboard settings).
    static var macDictationEnabled: Bool {
        let value = CFPreferencesCopyAppValue("Dictation Enabled" as CFString, "com.apple.assistant.support" as CFString)
        return (value as? Bool) ?? false
    }
}
