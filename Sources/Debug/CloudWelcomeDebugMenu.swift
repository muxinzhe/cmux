import SwiftUI

#if DEBUG
/// Disabled stubs in cmuxlite (Cloud Welcome removed).
struct CloudWelcomeDebugMenu: View {
    var body: some View { EmptyView() }
}

@MainActor @ViewBuilder
func cloudWelcomeDebugMenuItems() -> some View {
    EmptyView()
}
#endif
