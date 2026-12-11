import AppKit
import CmuxSettings
import Foundation

/// Applies MDM managed-policy transitions to a running app.
///
/// When the embedded-browser policy activates it runs the injected browser
/// enforcement (closing live browser panes) and posts
/// `BrowserAvailabilitySettings.didChangeNotification` so gated UI refreshes;
/// when the remote-control policy flips either way it runs the injected
/// mobile enforcement (`MobileHostService.syncToSettings()`, which tears the
/// host down or re-arms it); when the Cloud policy flips either way it runs
/// the injected Cloud enforcement (teardown of Cloud workspaces, providers,
/// and the managed VPN on activation; discovery restart on lift), and also at
/// construction when the policy is already forced; when the remote-connections
/// policy activates it runs the injected remote-connections enforcement
/// (disconnecting live remote workspaces and remote tmux mirrors), also at
/// construction. Every transition also posts
/// `ManagedDevicePolicy.didChangeNotification` so Settings UI re-reads the
/// resolver.
///
/// Managed-preference pushes do not reliably fire
/// `UserDefaults.didChangeNotification`, so the observer also re-evaluates on
/// app activation and on a periodic cadence (``recheckInterval``) — an MDM
/// push against a Mac that stays frontmost is enforced within one interval,
/// not only at the next activation.
@MainActor
final class ManagedPolicyEnforcementObserver {
    /// Upper bound on enforcement latency for out-of-band MDM pushes that
    /// fire no local notification. Justified periodic re-check: there is no
    /// callback API for managed-preference changes, and an enforcement
    /// deadline is the intended behavior (matches MDM check-in semantics).
    static let recheckInterval: Duration = .seconds(60)
    private let notificationCenter: NotificationCenter
    private let isBrowserDisabledByPolicy: () -> Bool
    private let browserURLAllowlistPolicy: () -> BrowserURLAllowlistPolicy
    private let isRemoteControlDisabledByPolicy: () -> Bool
    private let isDeviceDiscoveryDisabledByPolicy: () -> Bool
    private let isIncomingAccessDisabledByPolicy: () -> Bool
    private let isCloudDisabledByPolicy: () -> Bool
    private let isIrohDisabledByPolicy: () -> Bool
    private let socketControlPolicy: () -> SocketControlPolicyResolution
    private let capabilityPolicy: ManagedDevicePolicy
    private let enforceBrowserPolicy: () -> Void
    private let enforceBrowserURLAllowlistPolicy: () -> Void
    private let enforceRemoteControlPolicy: () -> Void
    private let enforceDeviceDiscoveryPolicy: () -> Void
    private let enforceIncomingAccessPolicy: () -> Void
    private let enforceCloudPolicy: () -> Void
    private let enforceRemoteConnectionsPolicy: () -> Void
    private let enforceComputerUsePolicy: () -> Void
    private let enforceSocketControlPolicy: () -> Void
    /// Keys whose runtime effect is a per-call read, a launch-time read, or a
    /// Settings lock: a transition only needs the change signal — except
    /// Computer Use, whose helper is re-applied on both directions.
    private static let settingsVisibleKeys: [ManagedDevicePolicyKey] = [
        .disableTelemetry, .disableAutoUpdate, .disableAutomationWebhooks,
        .disableTLSTrustBypass, .disableComputerUse, .disableCustomSidebars,
        .disableAICredentialUpload,
    ]
    private var settingsVisiblePolicyStates: [ManagedDevicePolicyKey: Bool]
    private var browserPolicyActive: Bool
    private var observedBrowserURLAllowlistPolicy: BrowserURLAllowlistPolicy
    private var remoteControlPolicyActive: Bool
    private var deviceDiscoveryPolicyActive: Bool
    private var incomingAccessPolicyActive: Bool
    private var cloudPolicyActive: Bool
    private var irohPolicyActive: Bool
    private var remoteConnectionsPolicyActive: Bool
    private var fileTransferPolicyActive: Bool
    private var socketControlPolicyState: SocketControlPolicyResolution
    private var observationTasks: [Task<Void, Never>] = []

    init(
        notificationCenter: NotificationCenter = .default,
        isBrowserDisabledByPolicy: @escaping () -> Bool = {
            BrowserAvailabilitySettings.isManagedByPolicy
        },
        browserURLAllowlistPolicy: @escaping () -> BrowserURLAllowlistPolicy = {
            BrowserURLAllowlistPolicy(defaults: .standard)
        },
        isRemoteControlDisabledByPolicy: @escaping () -> Bool = {
            MobileRemoteControlPolicy.isDisabled
        },
        isDeviceDiscoveryDisabledByPolicy: @escaping () -> Bool = {
            MobileRemoteControlPolicy.isDeviceDiscoveryDisabled()
        },
        isIncomingAccessDisabledByPolicy: @escaping () -> Bool = {
            MobileRemoteControlPolicy.isIncomingAccessDisabled()
        },
        isCloudDisabledByPolicy: @escaping () -> Bool = {
            ManagedDevicePolicy().isEnforced(.disableCloud)
        },
        isIrohDisabledByPolicy: @escaping () -> Bool = { ManagedIrohNetworkingPolicy.isDisabled },
        socketControlPolicy: @escaping () -> SocketControlPolicyResolution = {
            SocketControlPolicyResolver().resolve()
        },
        capabilityPolicy: ManagedDevicePolicy = ManagedDevicePolicy(),
        enforceBrowserPolicy: @escaping () -> Void,
        enforceBrowserURLAllowlistPolicy: @escaping () -> Void,
        enforceRemoteControlPolicy: @escaping () -> Void,
        enforceDeviceDiscoveryPolicy: @escaping () -> Void = {},
        enforceIncomingAccessPolicy: @escaping () -> Void = {},
        enforceCloudPolicy: @escaping () -> Void = {},
        enforceRemoteConnectionsPolicy: @escaping () -> Void = {},
        enforceComputerUsePolicy: @escaping () -> Void = {},
        enforceSocketControlPolicy: @escaping () -> Void = {}
    ) {
        self.notificationCenter = notificationCenter
        self.isBrowserDisabledByPolicy = isBrowserDisabledByPolicy
        self.browserURLAllowlistPolicy = browserURLAllowlistPolicy
        self.isRemoteControlDisabledByPolicy = isRemoteControlDisabledByPolicy
        self.isDeviceDiscoveryDisabledByPolicy = isDeviceDiscoveryDisabledByPolicy
        self.isIncomingAccessDisabledByPolicy = isIncomingAccessDisabledByPolicy
        self.isCloudDisabledByPolicy = isCloudDisabledByPolicy
        self.isIrohDisabledByPolicy = isIrohDisabledByPolicy
        self.socketControlPolicy = socketControlPolicy
        self.capabilityPolicy = capabilityPolicy
        self.enforceBrowserPolicy = enforceBrowserPolicy
        self.enforceBrowserURLAllowlistPolicy = enforceBrowserURLAllowlistPolicy
        self.enforceRemoteControlPolicy = enforceRemoteControlPolicy
        self.enforceDeviceDiscoveryPolicy = enforceDeviceDiscoveryPolicy
        self.enforceIncomingAccessPolicy = enforceIncomingAccessPolicy
        self.enforceCloudPolicy = enforceCloudPolicy
        self.enforceRemoteConnectionsPolicy = enforceRemoteConnectionsPolicy
        self.enforceComputerUsePolicy = enforceComputerUsePolicy
        self.enforceSocketControlPolicy = enforceSocketControlPolicy
        settingsVisiblePolicyStates = Self.settingsVisibleStates(capabilityPolicy)
        browserPolicyActive = isBrowserDisabledByPolicy()
        observedBrowserURLAllowlistPolicy = browserURLAllowlistPolicy()
        remoteControlPolicyActive = isRemoteControlDisabledByPolicy()
        deviceDiscoveryPolicyActive = isDeviceDiscoveryDisabledByPolicy()
        incomingAccessPolicyActive = isIncomingAccessDisabledByPolicy()
        cloudPolicyActive = isCloudDisabledByPolicy()
        irohPolicyActive = isIrohDisabledByPolicy()
        remoteConnectionsPolicyActive = capabilityPolicy.isEnforced(.disableRemoteConnections)
        fileTransferPolicyActive = capabilityPolicy.isEnforced(.disableFileTransfer)
        socketControlPolicyState = socketControlPolicy()
        if irohPolicyActive { enforceRemoteControlPolicy() }
        if cloudPolicyActive {
            // A profile may already be installed before launch. Enforce it at
            // startup so restored Cloud workspaces and providers are removed.
            enforceCloudPolicy()
        }
        if remoteConnectionsPolicyActive {
            // Same for remote connections: nothing cmux created may stay dialed.
            enforceRemoteConnectionsPolicy()
        }
        if settingsVisiblePolicyStates[.disableComputerUse] == true {
            // A profile installed before launch: stop the helper right away.
            enforceComputerUsePolicy()
        }
        observe(UserDefaults.didChangeNotification)
        observe(NSApplication.didBecomeActiveNotification)
        observationTasks.append(Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.recheckInterval)
                } catch {
                    break
                }
                guard let self else { break }
                self.reevaluate()
            }
        })
    }

    deinit {
        observationTasks.forEach { $0.cancel() }
    }

    private static func settingsVisibleStates(_ policy: ManagedDevicePolicy) -> [ManagedDevicePolicyKey: Bool] {
        Dictionary(uniqueKeysWithValues: settingsVisibleKeys.map { ($0, policy.isEnforced($0)) })
    }

    private func observe(_ name: Notification.Name) {
        let center = notificationCenter
        observationTasks.append(Task { @MainActor [weak self] in
            for await _ in center.notifications(named: name) {
                guard let self else { break }
                self.reevaluate()
            }
        })
    }

    /// Compares the current policy state to the last-seen state and runs the
    /// matching enforcement on a transition. Exposed for tests and for the
    /// startup call after construction.
    func reevaluate() {
        var anyTransition = false
        let browserNow = isBrowserDisabledByPolicy()
        if browserNow != browserPolicyActive {
            browserPolicyActive = browserNow
            anyTransition = true
            if browserNow {
                enforceBrowserPolicy()
            }
            // Both directions change the effective availability of gated UI.
            notificationCenter.post(
                name: BrowserAvailabilitySettings.didChangeNotification,
                object: nil
            )
        }
        let browserURLAllowlistNow = browserURLAllowlistPolicy()
        if browserURLAllowlistNow != observedBrowserURLAllowlistPolicy {
            observedBrowserURLAllowlistPolicy = browserURLAllowlistNow
            anyTransition = true
            enforceBrowserURLAllowlistPolicy()
        }
        let remoteNow = isRemoteControlDisabledByPolicy()
        if remoteNow != remoteControlPolicyActive {
            remoteControlPolicyActive = remoteNow
            anyTransition = true
            // syncToSettings() handles both teardown and re-arming.
            enforceRemoteControlPolicy()
        }
        let discoveryNow = isDeviceDiscoveryDisabledByPolicy()
        if discoveryNow != deviceDiscoveryPolicyActive {
            deviceDiscoveryPolicyActive = discoveryNow
            anyTransition = true
            enforceDeviceDiscoveryPolicy()
        }
        let incomingNow = isIncomingAccessDisabledByPolicy()
        if incomingNow != incomingAccessPolicyActive {
            incomingAccessPolicyActive = incomingNow
            anyTransition = true
            enforceIncomingAccessPolicy()
        }
        let cloudNow = isCloudDisabledByPolicy()
        if cloudNow != cloudPolicyActive {
            cloudPolicyActive = cloudNow
            anyTransition = true
            enforceCloudPolicy()
        }
        let irohNow = isIrohDisabledByPolicy()
        if irohNow != irohPolicyActive {
            irohPolicyActive = irohNow
            anyTransition = true
            enforceRemoteControlPolicy()
        }
        let remoteConnectionsNow = capabilityPolicy.isEnforced(.disableRemoteConnections)
        if remoteConnectionsNow != remoteConnectionsPolicyActive {
            remoteConnectionsPolicyActive = remoteConnectionsNow
            anyTransition = true
            // Activation ends every live cmux-created remote connection; a
            // lift needs no enforcement because the per-call gates read the
            // resolver on the next connect.
            if remoteConnectionsNow { enforceRemoteConnectionsPolicy() }
        }
        let fileTransferNow = capabilityPolicy.isEnforced(.disableFileTransfer)
        if fileTransferNow != fileTransferPolicyActive {
            // Transfers are momentary: nothing live to tear down, the next
            // upload reads the resolver.
            fileTransferPolicyActive = fileTransferNow
            anyTransition = true
        }
        let socketControlPolicyNow = socketControlPolicy()
        if socketControlPolicyNow != socketControlPolicyState {
            socketControlPolicyState = socketControlPolicyNow
            anyTransition = true
            // Reconcile through the same app-owned path used by Settings,
            // cmux.json reloads, and startup. SocketControlServer rotates its
            // authorization generation before accepting the new mode, which
            // revokes every old command and event-stream client.
            enforceSocketControlPolicy()
        }
        let settingsVisibleNow = Self.settingsVisibleStates(capabilityPolicy)
        if settingsVisibleNow != settingsVisiblePolicyStates {
            let computerUseChanged =
                settingsVisibleNow[.disableComputerUse] != settingsVisiblePolicyStates[.disableComputerUse]
            settingsVisiblePolicyStates = settingsVisibleNow
            anyTransition = true
            if computerUseChanged { enforceComputerUsePolicy() }
        }
        if anyTransition {
            // Settings UI re-reads the resolver on this signal.
            notificationCenter.post(
                name: ManagedDevicePolicy.didChangeNotification,
                object: nil
            )
        }
    }
}

// MARK: - Managed Capability Policies

/// MDM master switches for the capabilities that reach off this Mac.
///
/// Each type is the single authoritative answer to "may cmux do this at all",
/// so every entry point (UI, command palette, menus, CLI, socket, session
/// restore, automation) composes the same check instead of repeating the
/// resolver lookup. All of them default to *allowed*: an unmanaged Mac, and a
/// managed Mac whose profile does not force the key, behave exactly as before.
///
/// Decisions read only the forced-preference resolver. Tests inject a resolver
/// into the resource owner instead of replacing process-wide policy state.
/// lint:allow namespace-type: moved unchanged from the app target, where it was an internal static namespace; reshaping it is a separate change from this package move.
public enum ManagedRemoteConnectionsPolicy: Sendable {
    private static let policy = ManagedDevicePolicy()

    /// Whether a profile forces `DisableRemoteConnections`.
    public static var isDisabled: Bool {
        return policy.isEnforced(.disableRemoteConnections)
    }

    public static var isEnabled: Bool { !isDisabled }

    /// The message shown wherever a refusal surfaces to the user.
    public static var disabledMessage: String {
        String(
            localized: "managedPolicy.remoteConnections.disabled",
            defaultValue: "Remote connections are disabled by your organization."
        )
    }
}

/// MDM master switch for cmux-mediated file transfer.
/// lint:allow namespace-type: moved unchanged from the app target, where it was an internal static namespace; reshaping it is a separate change from this package move.
public enum ManagedFileTransferPolicy: Sendable {
    private static let policy = ManagedDevicePolicy()

    /// Whether a profile forces `DisableFileTransfer`.
    public static var isDisabled: Bool {
        return policy.isEnforced(.disableFileTransfer)
    }

    public static var isEnabled: Bool { !isDisabled }

    public static var disabledMessage: String {
        String(
            localized: "managedPolicy.fileTransfer.disabled",
            defaultValue: "File transfer is disabled by your organization."
        )
    }

    /// The failure handed to upload callers. An `NSError` rather than a new
    /// `RemoteDropUploadError` case, so the shared package enum keeps its
    /// exhaustive switches intact.
    public static func refusalError() -> NSError {
        NSError(
            domain: refusalErrorDomain,
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: disabledMessage]
        )
    }

    static let refusalErrorDomain = "cmux.managedPolicy.fileTransfer"

    /// Whether `error` is this policy's refusal (as opposed to a transport
    /// failure), so a drop or paste handler can explain it instead of beeping.
    public static func isRefusal(_ error: Error) -> Bool {
        (error as NSError).domain == refusalErrorDomain
    }

    /// Tells the user why the drop or paste did nothing. The failure handlers
    /// otherwise reduce every upload error to a beep, which would leave a
    /// managed refusal indistinguishable from a broken connection. Callable
    /// from any context: the alert is presented on the main actor.
    public static func presentRefusal() {
        let message = disabledMessage
        let detail = String(
            localized: "managedPolicy.fileTransfer.refusalDetail",
            defaultValue: "cmux did not upload the file. Your organization's device policy disables file transfer through cmux."
        )
        let present: @MainActor () -> Void = {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = detail
            alert.alertStyle = .informational
            alert.runModal()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(present)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(present) }
        }
    }
}

/// MDM master switch for cmux Cloud (`DisableCloud`), for the gates that
/// have no injectable resolver of their own: the action chokepoint, the
/// non-`vm.*` control-plane socket verbs, and the control-plane clients.
/// `VMClient`, the tunnel coordinator, and session restore keep their
/// injected resolvers.
/// lint:allow namespace-type: moved unchanged from the app target, where it was an internal static namespace; reshaping it is a separate change from this package move.
public enum ManagedCloudPolicy: Sendable {
    private static let policy = ManagedDevicePolicy()

    /// Disabled permanently in cmuxlite (Cloud features removed).
    public static var isDisabled: Bool {
        true
    }

    public static var isEnabled: Bool { !isDisabled }

    /// The stable socket error code every Cloud refusal carries.
    public static let socketErrorCode = "cloud_disabled"

    public static var disabledMessage: String {
        String(
            localized: "cloud.managed.disabled",
            defaultValue: "Cloud Machines are disabled by your administrator."
        )
    }
}

/// MDM master switch for uploading local AI credentials (Claude/Codex OAuth
/// tokens, Anthropic/OpenAI API keys) to the cmux tenant. Independent of
/// `DisableCloud`, which already refuses the same families.
/// lint:allow namespace-type: moved unchanged from the app target, where it was an internal static namespace; reshaping it is a separate change from this package move.
public enum ManagedAICredentialUploadPolicy: Sendable {
    private static let policy = ManagedDevicePolicy()

    /// Whether a profile forces `DisableAICredentialUpload`.
    public static var isDisabled: Bool {
        return policy.isEnforced(.disableAICredentialUpload)
    }

    public static var isEnabled: Bool { !isDisabled }

    public static let socketErrorCode = "ai_credential_upload_disabled"

    public static var disabledMessage: String {
        String(
            localized: "managedPolicy.aiCredentialUpload.disabled",
            defaultValue: "Uploading AI account credentials is disabled by your organization."
        )
    }

    public static func refusalError() -> ManagedPolicyRefusal {
        ManagedPolicyRefusal(message: disabledMessage)
    }
}

/// A managed-policy refusal thrown from a service boundary. Its description
/// is the user-facing message, so socket and CLI error paths print it as-is.
public struct ManagedPolicyRefusal: Error, CustomStringConvertible, LocalizedError {
    public let message: String
    public var description: String { message }
    public var errorDescription: String? { message }

    public init(
        message: String
    ) {
        self.message = message
    }
}

/// MDM master switch for cmux-managed Iroh networking.
/// lint:allow namespace-type: moved unchanged from the app target, where it was an internal static namespace; reshaping it is a separate change from this package move.
public enum ManagedIrohNetworkingPolicy: Sendable {
    private static let policy = ManagedDevicePolicy()

    /// Whether a profile forces `DisableIrohNetworking`.
    public static var isDisabled: Bool {
        return policy.isEnforced(.disableIrohNetworking)
    }

    public static var isEnabled: Bool { !isDisabled }

    public static var disabledMessage: String {
        String(
            localized: "managedPolicy.irohNetworking.disabled",
            defaultValue: "cmux relay networking is disabled by your organization."
        )
    }
}

/// Cloud Machines feature gate — permanently disabled in cmuxlite.
public enum CloudMachinesFeature: Sendable {
    public static var isEnabled: Bool { false }
    public static var isAvailable: Bool { false }
    public static func offMainIsEnabled() -> Bool { false }
    public static func offMainIsAvailable() -> Bool { false }
    public static var disabledMessage: String { ManagedCloudPolicy.disabledMessage }
}

/// Minimal URL callback scheme helper retained for SSH / local deep links.
public enum AuthEnvironment: Sendable {
    public static var callbackScheme: String {
        callbackScheme(
            environment: ProcessInfo.processInfo.environment,
            bundleIdentifier: Bundle.main.bundleIdentifier
        )
    }

    public static func callbackScheme(
        environment: [String: String],
        bundleIdentifier: String?
    ) -> String {
        #if DEBUG
        return callbackScheme(environment: environment, bundleIdentifier: bundleIdentifier, isDebugBuild: true)
        #else
        return callbackScheme(environment: environment, bundleIdentifier: bundleIdentifier, isDebugBuild: false)
        #endif
    }

    public static func callbackScheme(
        environment: [String: String],
        bundleIdentifier: String?,
        isDebugBuild: Bool
    ) -> String {
        if let overridden = environment["CMUX_AUTH_CALLBACK_SCHEME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !overridden.isEmpty {
            return overridden
        }
        if isDebugBuild {
            if let tag = environment["CMUX_TAG"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !tag.isEmpty,
               let schemeTag = sanitizedCallbackSchemeTag(tag) {
                return "cmuxlite-dev-\(schemeTag)"
            }
            return "cmuxlite-dev"
        }
        if bundleIdentifier == "com.cmuxlite.app.nightly" || bundleIdentifier == "com.cmuxterm.app.nightly" {
            return "cmuxlite-nightly"
        }
        if bundleIdentifier == "com.cmuxlite.app.rc" || bundleIdentifier == "com.cmuxterm.app.rc" {
            return "cmuxlite-rc"
        }
        return "cmuxlite"
    }

    private static func sanitizedCallbackSchemeTag(_ rawTag: String) -> String? {
        let lowercased = rawTag.lowercased()
        var result = ""
        var previousWasHyphen = false
        for scalar in lowercased.unicodeScalars {
            let isAllowed = (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
            if isAllowed {
                result.unicodeScalars.append(scalar)
                previousWasHyphen = false
            } else if !previousWasHyphen {
                result.append("-")
                previousWasHyphen = true
            }
        }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return result.isEmpty ? nil : result
    }
}
