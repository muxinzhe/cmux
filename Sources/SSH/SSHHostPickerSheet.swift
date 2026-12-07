import CmuxFoundation
import SwiftUI

struct SSHHostPickerSheet: View {
    @Bindable var viewModel: SSHHostPickerViewModel
    let onDismiss: () -> Void

    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            searchBar

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            hostList
            footer
        }
        .padding(16)
        .frame(width: 520, height: 420)
        .onAppear {
            viewModel.reloadHosts()
            isSearchFocused = true
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(
                    localized: "sshHostPicker.title",
                    defaultValue: "Connect to SSH Host"
                ))
                .font(.headline)

                Text(String(
                    localized: "sshHostPicker.subtitle",
                    defaultValue: "Sessions run inside the remote cmuxd daemon and stay alive across disconnects."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                viewModel.reloadHosts()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help(String(
                localized: "sshHostPicker.refresh.tooltip",
                defaultValue: "Reload ~/.ssh/config"
            ))
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(
                String(
                    localized: "sshHostPicker.search.placeholder",
                    defaultValue: "Filter ~/.ssh/config hosts or type user@host…"
                ),
                text: $viewModel.searchQuery
            )
            .textFieldStyle(.plain)
            .focused($isSearchFocused)
            .onSubmit {
                submitPrimaryMatch()
            }

            if !viewModel.searchQuery.isEmpty {
                Button {
                    viewModel.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private var hostList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if let custom = viewModel.customDestinationCandidate {
                    customDestinationRow(custom)
                }

                if viewModel.isLoading && viewModel.hosts.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(
                            localized: "sshHostPicker.loading",
                            defaultValue: "Reading ~/.ssh/config…"
                        ))
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 36)
                } else if viewModel.filteredHosts.isEmpty && viewModel.customDestinationCandidate == nil {
                    Text(String(
                        localized: "sshHostPicker.empty",
                        defaultValue: "No matching hosts found in ~/.ssh/config. Type a destination such as user@host above to connect."
                    ))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 36)
                } else {
                    ForEach(viewModel.filteredHosts) { entry in
                        hostRow(entry)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func hostRow(_ entry: SSHConfigHostEntry) -> some View {
        let status = viewModel.existingWorkspaceStatus(for: entry.alias)
        return Button {
            if viewModel.connect(entry: entry) {
                onDismiss()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.alias)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)

                        if let proxyJump = entry.proxyJump, !proxyJump.isEmpty {
                            let format = String(
                                localized: "sshHostPicker.proxyJumpBadge",
                                defaultValue: "via %@"
                            )
                            Text(String.localizedStringWithFormat(format, proxyJump))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }

                    Text(entry.displaySummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                statusBadge(status)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func customDestinationRow(_ destination: String) -> some View {
        let format = String(
            localized: "sshHostPicker.connectCustom",
            defaultValue: "Connect to %@"
        )
        return Button {
            if viewModel.connect(destination: destination) {
                onDismiss()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "terminal")
                    .foregroundStyle(.tint)
                    .frame(width: 18)
                Text(String.localizedStringWithFormat(format, destination))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text(String(
                    localized: "sshHostPicker.connectAction",
                    defaultValue: "Connect"
                ))
                .font(.caption.weight(.medium))
                .foregroundStyle(.tint)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func statusBadge(_ status: SSHHostPickerViewModel.ExistingWorkspaceStatus?) -> some View {
        switch status {
        case .connected:
            Text(String(
                localized: "sshHostPicker.status.connected",
                defaultValue: "Connected"
            ))
            .font(.caption2.weight(.medium))
            .foregroundStyle(.green)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.green.opacity(0.14), in: Capsule())
        case .connecting:
            Text(String(
                localized: "sshHostPicker.status.connecting",
                defaultValue: "Connecting"
            ))
            .font(.caption2.weight(.medium))
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.orange.opacity(0.14), in: Capsule())
        case .disconnected:
            Text(String(
                localized: "sshHostPicker.status.reconnect",
                defaultValue: "Reconnect"
            ))
            .font(.caption2.weight(.medium))
            .foregroundStyle(.blue)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.blue.opacity(0.14), in: Capsule())
        case nil:
            Text(String(
                localized: "sshHostPicker.connectAction",
                defaultValue: "Connect"
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button(String(localized: "common.cancel", defaultValue: "Cancel")) {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    private func submitPrimaryMatch() {
        if let first = viewModel.filteredHosts.first {
            if viewModel.connect(entry: first) {
                onDismiss()
            }
        } else if let custom = viewModel.customDestinationCandidate {
            if viewModel.connect(destination: custom) {
                onDismiss()
            }
        }
    }
}
