import CmuxAuthRuntime
import CmuxCloud
import CmuxPhonePush
import Foundation
import Observation

/// Disabled Phone Push / Phone Reply / Presence / DeviceRegistry / PairedMacBackup / ConnectivityInvalidation stubs in cmuxlite.
enum PhonePushSettings {
    static let forwardEnabledKey = "forwardNotificationsToPhone"
    static let hideContentKey = "forwardNotificationsHideContent"
    static let forwardModeKey = "forwardNotificationsToPhoneMode"
}

struct PhonePushConfiguration: Equatable, Sendable {
    let forwardingEnabled: Bool
    let mode: PhoneForwardingMode
    let hideContent: Bool

    static let disabled = PhonePushConfiguration(
        forwardingEnabled: false,
        mode: .onlyWhenAway,
        hideContent: false
    )

    init(forwardingEnabled: Bool = false, mode: PhoneForwardingMode = .onlyWhenAway, hideContent: Bool = false) {
        self.forwardingEnabled = forwardingEnabled
        self.mode = mode
        self.hideContent = hideContent
    }

    init(defaults: UserDefaults) {
        self = .disabled
    }
}

@MainActor
@Observable
final class PhonePushConfigurationState {
    fileprivate(set) var configuration: PhonePushConfiguration = .disabled
}

enum PhonePushForwardAdmission: Sendable {
    case disabled
    case forwarded
}

@MainActor
final class PhonePushClient {
    static let shared = PhonePushClient()
    static let settingsDidChangeNotification = Notification.Name("cmux.phonePush.settingsDidChange")

    let configurationState = PhonePushConfigurationState()

    func configure(auth: AuthCoordinator) {}
    func reloadConfigurationFromDefaults() {}
    func configuration() -> PhonePushConfiguration { .disabled }

    @discardableResult
    func updateSettings(
        forwardingEnabled: Bool? = nil,
        mode: PhoneForwardingMode? = nil,
        hideContent: Bool? = nil,
        defaults: UserDefaults = .standard
    ) -> PhonePushConfiguration {
        .disabled
    }

    @discardableResult
    func forward(_ notification: TerminalNotification, badgeCount: Int) -> PhonePushForwardAdmission {
        .disabled
    }

    @discardableResult
    func forwardTest(badgeCount: Int) -> PhonePushForwardAdmission {
        .disabled
    }

    @discardableResult
    func forwardDismissed(ids: [String], badgeCount: Int) -> PhonePushForwardAdmission {
        .disabled
    }
}

@MainActor
final class PhoneReplyInboxClient {
    static let shared = PhoneReplyInboxClient()
    func configure(auth: AuthCoordinator) {}
}

@MainActor
final class PhoneReplyInboxCoordinator {
    static let shared = PhoneReplyInboxCoordinator()

    enum InjectionOutcome {
        case delivered
        case permanentlyUndeliverable
        case retryable
    }

    var injectTerminalInput: (@MainActor ([String: Any], Bool) async -> InjectionOutcome)?

    func configure(client: PhoneReplyInboxClient) {}
    func sweepSoon(reason: String) {}
}

@MainActor
final class PresenceHeartbeatClient {
    static let shared = PresenceHeartbeatClient()
    nonisolated static func resolvedServiceURL() -> URL? { nil }
    func configure(auth: AuthCoordinator) {}
    func appWillTerminate() {}
}

@MainActor
final class DeviceRegistryClient {
    static let shared = DeviceRegistryClient()
    func configure(auth: AuthCoordinator) {}
    func beginSignOut() {}
    func withdrawForSignOut(accessToken: String?, refreshToken: String?) async {}
}

@MainActor
final class MacPairedMacBackupPublisher {
    static let shared = MacPairedMacBackupPublisher()
    func configure(auth: AuthCoordinator) {}
}

@MainActor
final class ConnectivityInvalidationSubscriberCoordinator {
    init() {}
    func configure(auth: AuthCoordinator) {}
    func appWillTerminate() {}
}
