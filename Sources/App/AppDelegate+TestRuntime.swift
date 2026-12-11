import Foundation

extension AppDelegate {
    nonisolated static func isRunningUnderXCTest(environment: [String: String]) -> Bool {
        // The CI wrapper uses xcodebuild's TEST_RUNNER_ forwarding so its marker
        // exists before XCTest connects. Standard XCTest keys cover other paths.
        if environment["CMUX_TEST_PROCESS"] == "1" { return true }
        if environment["XCTestConfigurationFilePath"] != nil { return true }
        if environment["XCTestBundlePath"] != nil { return true }
        if environment["XCTestSessionIdentifier"] != nil { return true }
        if environment["XCInjectBundle"] != nil { return true }
        if environment["XCInjectBundleInto"] != nil { return true }
        if environment["DYLD_INSERT_LIBRARIES"]?.contains("libXCTest") == true { return true }
        if environment.keys.contains(where: { $0.hasPrefix("CMUX_UI_TEST_") }) { return true }
        return false
    }

    func isRunningUnderXCTest(_ env: [String: String]) -> Bool {
        Self.isRunningUnderXCTest(environment: env)
    }

}
