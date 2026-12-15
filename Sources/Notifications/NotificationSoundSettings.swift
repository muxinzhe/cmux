import AppKit
import CmuxSettings
import Foundation
import UserNotifications

enum NotificationSoundSettings {
    struct SoundOption: Identifiable, Hashable, Sendable {
        let value: String
        let label: String
        var id: String { value }
    }

    static let key = "notificationSound"
    static let defaultValue = "default"
    static let customFilePathKey = "notificationCustomSoundFilePath"
    static let defaultCustomFilePath = ""
    static let customCommandKey = "notificationCommand"
    static let defaultCustomCommand = ""
    static let soundWhenFocusedKey = "notificationSoundWhenFocused"

    static let systemSounds: [SoundOption] = [
        SoundOption(value: "default", label: "Default"),
        SoundOption(value: "none", label: "None"),
        SoundOption(value: "Basso", label: "Basso"),
        SoundOption(value: "Blow", label: "Blow"),
        SoundOption(value: "Bottle", label: "Bottle"),
        SoundOption(value: "Frog", label: "Frog"),
        SoundOption(value: "Funk", label: "Funk"),
        SoundOption(value: "Glass", label: "Glass"),
        SoundOption(value: "Hero", label: "Hero"),
        SoundOption(value: "Morse", label: "Morse"),
        SoundOption(value: "Ping", label: "Ping"),
        SoundOption(value: "Pop", label: "Pop"),
        SoundOption(value: "Purr", label: "Purr"),
        SoundOption(value: "Sosumi", label: "Sosumi"),
        SoundOption(value: "Submarine", label: "Submarine"),
        SoundOption(value: "Tink", label: "Tink"),
    ]

    static func selectedSoundValue(defaults: UserDefaults = .standard) -> String {
        let raw = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return defaultValue }
        return raw
    }

    static func soundWhenFocused(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: soundWhenFocusedKey)
    }

    static func nativeNotificationSound(defaults: UserDefaults = .standard) -> UNNotificationSound? {
        let value = selectedSoundValue(defaults: defaults)
        switch value {
        case "none":
            return nil
        case "default", "custom":
            return .default
        default:
            return UNNotificationSound(named: UNNotificationSoundName("\(value).aiff"))
        }
    }

    @MainActor
    @discardableResult
    static func playSelectedSound(defaults: UserDefaults = .standard) -> Bool {
        playSound(value: selectedSoundValue(defaults: defaults))
    }

    @MainActor
    @discardableResult
    static func previewSound(value: String, customFilePath: String = "") async -> Bool {
        _ = customFilePath
        return playSound(value: value)
    }

    @MainActor
    @discardableResult
    static func playSound(value: String) -> Bool {
        switch value {
        case "none":
            return false
        case "default", "custom":
            NSSound.beep()
            return true
        default:
            if let sound = NSSound(named: NSSound.Name(value)) {
                sound.play()
                return true
            }
            NSSound.beep()
            return true
        }
    }

    static func validateCustomSoundFileForSelection(path: String) async -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return FileManager.default.isReadableFile(atPath: trimmed)
    }
}

enum NotificationBadgeSettings {
    static let dockBadgeEnabledKey = "notificationDockBadgeEnabled"
    static let defaultDockBadgeEnabled = true

    static func isDockBadgeEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: dockBadgeEnabledKey) as? Bool ?? defaultDockBadgeEnabled
    }
}

enum NotificationPaneRingSettings {
    static let enabledKey = "notificationPaneRingEnabled"
    static let defaultEnabled = true
}

enum NotificationPaneFlashSettings {
    static let enabledKey = "notificationPaneFlashEnabled"
    static let defaultEnabled = true
    static let doubleBlinkKey = "notificationPaneFlashDoubleBlink"
    static let defaultDoubleBlink = true
    static let onTypingKey = "notificationPaneFlashOnTyping"
    static let defaultOnTyping = true
    static let themeColorKey = "notificationPaneFlashThemeColor"
    static let defaultThemeColor = false

    static func usesDoubleBlink(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: doubleBlinkKey) as? Bool ?? defaultDoubleBlink
    }

    static func flashesOnTyping(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: onTypingKey) as? Bool ?? defaultOnTyping
    }

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? defaultEnabled
    }

    static func usesThemeColor(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: themeColorKey) as? Bool ?? defaultThemeColor
    }
}
