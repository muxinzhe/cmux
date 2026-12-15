import SwiftUI

struct NotificationsPage: View {
    let isFocused: Bool
    let isVisibleInUI: Bool

    @EnvironmentObject var notificationStore: TerminalNotificationStore
    @EnvironmentObject var tabManager: TabManager

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(String(localized: "notifications.title", defaultValue: "Notifications"))
                    .font(.title2.weight(.semibold))
                Spacer()
                if notificationStore.notificationMenuSnapshot.hasNotifications {
                    Button(String(localized: "notifications.clearAll", defaultValue: "Clear All")) {
                        notificationStore.clearAll()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if notificationStore.notifications.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bell.slash")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(String(localized: "notifications.empty.title", defaultValue: "No notifications yet"))
                        .font(.headline)
                    Text(String(localized: "notifications.empty.description", defaultValue: "Terminal and SSH notifications will appear here."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let tabTitles = AppDelegate.shared?.tabTitlesByTabId() ?? [:]
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(notificationStore.notifications) { notification in
                            HStack(alignment: .top, spacing: 10) {
                                Circle()
                                    .fill(notification.isRead ? Color.clear : Color.accentColor)
                                    .frame(width: 8, height: 8)
                                    .padding(.top, 6)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(notification.title.isEmpty ? "Notification" : notification.title)
                                            .font(.body.weight(notification.isRead ? .regular : .semibold))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(tabTitles[notification.tabId] ?? "")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if !notification.subtitle.isEmpty {
                                        Text(notification.subtitle)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    if !notification.body.isEmpty {
                                        Text(notification.body)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary.opacity(0.85))
                                            .lineLimit(3)
                                    }
                                }

                                Button {
                                    notificationStore.remove(id: notification.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.secondary.opacity(notification.isRead ? 0.05 : 0.12))
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                _ = AppDelegate.shared?.openTerminalNotification(notification)
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
