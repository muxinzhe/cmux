import Foundation

extension MachinesPanelViewModel {
    enum CloudListProblem: Equatable, Sendable {
        case sessionRejected
        case requiresPro
        case unreachable
    }

    static func classifyListFailure(_ error: any Error) -> CloudListProblem {
        .unreachable
    }
}
