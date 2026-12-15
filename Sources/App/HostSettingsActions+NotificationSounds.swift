import CmuxSettingsUI
import Foundation

extension HostSettingsActions {
    func notificationSoundAgentOptions() async -> [NotificationSoundAgentOption] {
        []
    }

    func validateNotificationSoundFile(path: String) async -> Bool {
        await NotificationSoundSettings.validateCustomSoundFileForSelection(path: path)
    }
}
