import CmuxSettingsUI
import Foundation

/// ComputerUse is stripped in cmuxlite; these disabled stubs preserve settings/AppDelegate wiring.
@MainActor
final class ComputerUseRuntimeService {
    init() {}
    func setEnabled(_ enabled: Bool) async {}
}

@MainActor
final class ComputerUseOnboardingWindowController {
    enum StartingPoint {
        case accessibility
        case screenRecording
    }
}

@MainActor
final class ComputerUseUXCoordinator {
    init() {}
    func install(focusSurface: @escaping @MainActor (UUID, UUID, @escaping () -> Bool) -> Void) {}
    func teardownForTermination() {}
    func presentOnboardingFromSettings(startingAt: ComputerUseOnboardingWindowController.StartingPoint) {}
}

extension HostSettingsActions {
    func refreshComputerUsePermissions() async {}
    func computerUseAccessibilityGranted() -> Bool { false }
    func computerUseScreenRecordingGranted() -> Bool { false }
    func computerUsePermissionStatusIsKnown() -> Bool { false }
    func requestComputerUseAccessibility() {}
    func requestComputerUseScreenRecording() {}
    func openComputerUseAccessibilitySettings() {}
    func openComputerUseScreenRecordingSettings() {}

    func setRunComputerUseOnboardingAction(
        _ action: @escaping @MainActor (ComputerUseOnboardingWindowController.StartingPoint) -> Void
    ) {
        runComputerUseOnboardingAction = action
    }

    func computerUseSetupStatus() -> ComputerUseSetupStatus {
        ComputerUseSetupStatus(
            enabled: false,
            helperAvailable: false,
            accessibilityGranted: false,
            screenRecordingGranted: false,
            captureVerified: false
        )
    }

    func computerUseSetupSnapshot() -> ComputerUseSettingsSnapshot {
        ComputerUseSettingsSnapshot(
            enabled: false,
            status: computerUseSetupStatus(),
            accessibilityGranted: false,
            screenRecordingGranted: false,
            permissionStatusIsKnown: false
        )
    }

    func finishComputerUseSetup() {}

    func computerUseSetupUpdates() -> AsyncStream<Void> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }
}

extension AppDelegate {
    @discardableResult
    func presentComputerUseOnboarding(
        startingAt: ComputerUseOnboardingWindowController.StartingPoint? = nil
    ) -> Bool {
        false
    }
}
