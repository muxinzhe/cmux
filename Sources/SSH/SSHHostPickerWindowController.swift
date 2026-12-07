import AppKit
import SwiftUI

@MainActor
final class SSHHostPickerWindowController {
    private var activeSheetWindow: NSWindow?
    private weak var parentWindow: NSWindow?

    func present(on window: NSWindow?, tabManager: TabManager) {
        dismiss()

        let viewModel = SSHHostPickerViewModel(tabManager: tabManager)
        let rootView = SSHHostPickerSheet(viewModel: viewModel) { [weak self] in
            self?.dismiss()
        }
        let hostingController = NSHostingController(rootView: rootView)
        let sheetWindow = NSWindow(contentViewController: hostingController)
        sheetWindow.title = String(
            localized: "sshHostPicker.title",
            defaultValue: "Connect to SSH Host"
        )
        sheetWindow.styleMask = [.titled, .closable]
        sheetWindow.isReleasedWhenClosed = false

        activeSheetWindow = sheetWindow
        parentWindow = window

        if let window {
            window.beginSheet(sheetWindow) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.activeSheetWindow = nil
                    self?.parentWindow = nil
                }
            }
        } else {
            sheetWindow.center()
            sheetWindow.makeKeyAndOrderFront(nil)
        }
    }

    func dismiss() {
        guard let sheetWindow = activeSheetWindow else { return }
        if let parentWindow {
            parentWindow.endSheet(sheetWindow)
        } else {
            sheetWindow.close()
        }
        activeSheetWindow = nil
        parentWindow = nil
    }
}
