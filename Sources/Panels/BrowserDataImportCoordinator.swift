import Foundation
import Observation

/// Browser data import is stripped in cmuxlite.
struct InstalledBrowserCandidate: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
}

struct BrowserInstalledBrowserDetector: Sendable {
    init() {}
    func summaryText(for browsers: [InstalledBrowserCandidate]) -> String { "" }
}

@Observable
@MainActor
final class BrowserDataImportCoordinator {
    init() {}
    func detectInstalledBrowsers() async -> [InstalledBrowserCandidate] { [] }
    @discardableResult
    func presentImportDialog(defaultDestinationProfileID: UUID? = nil) -> Bool { false }
}
