import XCTest
import Foundation
import Darwin

/// Shared harness for socket-driven browser fixture tests.
///
/// Launches the app with a unique tagged debug socket (same conventions as
/// `AutomationSocketUITests`), exposes V2 request helpers (newline-delimited
/// `{id, method, params}` JSON over the unix socket; responses carry
/// `ok`/`result`/`error`), and helpers to open a browser split and navigate
/// it to a local fixture page under `cmuxUITests/BrowserFixtures/`.
///
/// Socket interaction suites use the socket
/// `browser.*` interaction methods (click/fill/press/select/focus);
/// `browser.eval` is used only to read page state for assertions.
/// Native input suites use this harness only for setup, then XCUITest input.
class BrowserFixtureSocketTestCase: XCTestCase {
    private(set) var socketPath = ""
    private var diagnosticsPath = ""
    private var launchTag = ""
    private(set) var app: XCUIApplication?

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        socketPath = "/tmp/cmux-debug-\(UUID().uuidString).sock"
        diagnosticsPath = "/tmp/cmux-ui-test-browser-fixtures-\(UUID().uuidString).json"
        launchTag = "ui-tests-browser-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: diagnosticsPath)
        try? FileManager.default.removeItem(atPath: taggedSocketPath())
    }

    override func tearDown() {
        app?.terminate()
        app = nil
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: diagnosticsPath)
        try? FileManager.default.removeItem(atPath: taggedSocketPath())
        super.tearDown()
    }

    // MARK: - Launch

    @discardableResult
    func launchApp(additionalLaunchArguments: [String] = []) throws -> XCUIApplication {
        let app = XCUIApplication.cmuxTestApplication()
        app.launchArguments += [
            "-socketControlMode", "allowAll",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ] + additionalLaunchArguments
        app.launchEnvironment["CMUX_UI_TEST_MODE"] = "1"
        app.launchEnvironment["CMUX_SOCKET_ENABLE"] = "1"
        app.launchEnvironment["CMUX_SOCKET_MODE"] = "allowAll"
        app.launchEnvironment["CMUX_SOCKET_PATH"] = socketPath
        app.launchEnvironment["CMUX_ALLOW_SOCKET_OVERRIDE"] = "1"
        app.launchEnvironment["CMUX_UI_TEST_SOCKET_SANITY"] = "1"
        app.launchEnvironment["CMUX_UI_TEST_DIAGNOSTICS_PATH"] = diagnosticsPath
        // Debug launches require a tag outside reload.sh; provide one in UITests so CI
        // does not fail with "Application ... does not have a process ID".
        app.launchEnvironment["CMUX_TAG"] = launchTag
        if let path = ProcessInfo.processInfo.environment["PATH"], !path.isEmpty {
            app.launchEnvironment["PATH"] = path
        }
        self.app = app
        // On headless CI runners (no GUI session), XCUIApplication.launch()
        // blocks ~60s then fails with "Failed to activate application
        // (current state: Running Background)". Mark this as an expected
        // failure so the test can continue: these tests are socket-driven and
        // browser webviews mount in the app windows regardless of activation.
        let activationOptions = XCTExpectedFailure.Options()
        activationOptions.isStrict = false
        XCTExpectFailure("App activation may fail on headless CI runners", options: activationOptions) {
            app.launch()
        }
        if app.state != .runningForeground {
            XCTAssertTrue(
                app.state == .runningBackground,
                "Expected app to be running for browser fixture test. state=\(app.state.rawValue)"
            )
        }
        XCTAssertTrue(
            waitForSocketPong(timeout: 12.0),
            "Expected socket ping at \(socketPath). diagnostics=\(loadDiagnostics())"
        )
        return app
    }


    // MARK: - V2 socket helpers

    /// Sends one V2 request and returns the raw response envelope
    /// (`{"id":…,"ok":…,"result"/"error":…}`), or nil if the socket did not answer.
    func socketEnvelope(
        method: String,
        params: [String: Any],
        responseTimeout: TimeInterval = 8.0
    ) -> [String: Any]? {
        let request: [String: Any] = [
            "id": UUID().uuidString,
            "method": method,
            "params": params,
        ]
        return ControlSocketClient(path: socketPath, responseTimeout: responseTimeout).sendJSON(request)
    }

    /// Sends one V2 request, asserts `ok == true`, and returns `result`.
    @discardableResult
    func socketResult(
        method: String,
        params: [String: Any],
        responseTimeout: TimeInterval = 8.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [String: Any] {
        let envelope = try XCTUnwrap(
            socketEnvelope(method: method, params: params, responseTimeout: responseTimeout),
            "No socket response for \(method)",
            file: file,
            line: line
        )
        XCTAssertEqual(
            envelope["ok"] as? Bool,
            true,
            "\(method) failed: \(envelope)",
            file: file,
            line: line
        )
        return envelope["result"] as? [String: Any] ?? [:]
    }

    // MARK: - Browser fixture helpers

    /// Resolves a fixture page next to this source file (works in CI checkouts,
    /// no test-bundle resource wiring needed).
    static func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("BrowserFixtures/\(name).html")
    }

    /// Creates a fresh workspace and opens a URL-less browser split in it.
    /// Returns the browser surface id (UUID string).
    func openBrowserSurface(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        let workspace = try socketResult(
            method: "workspace.create",
            params: ["title": "Browser fixture \(name)", "focus": true],
            file: file,
            line: line
        )
        let workspaceID = try XCTUnwrap(
            workspace["workspace_id"] as? String,
            "workspace.create returned no workspace_id: \(workspace)",
            file: file,
            line: line
        )
        let sourceSurfaceID = try XCTUnwrap(
            workspace["surface_id"] as? String,
            "workspace.create returned no surface_id: \(workspace)",
            file: file,
            line: line
        )
        let opened = try socketResult(
            method: "browser.open_split",
            params: ["workspace_id": workspaceID, "surface_id": sourceSurfaceID],
            responseTimeout: 15.0,
            file: file,
            line: line
        )
        return try XCTUnwrap(
            opened["surface_id"] as? String,
            "browser.open_split returned no surface_id: \(opened)",
            file: file,
            line: line
        )
    }

    /// Opens a browser split, navigates it to the named fixture, and waits
    /// for `document.readyState === "complete"`.
    func openFixture(
        _ fixtureName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        let surfaceID = try openBrowserSurface(file: file, line: line)
        let url = Self.fixtureURL(fixtureName)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: url.path),
            "Missing browser fixture: \(url.path)",
            file: file,
            line: line
        )
        try socketResult(
            method: "browser.navigate",
            params: ["surface_id": surfaceID, "url": url.absoluteString],
            responseTimeout: 15.0,
            file: file,
            line: line
        )
        try socketResult(
            method: "browser.wait",
            params: ["surface_id": surfaceID, "load_state": "complete", "timeout_ms": 10_000],
            responseTimeout: 16.0,
            file: file,
            line: line
        )
        return surfaceID
    }

    // MARK: - Read-only page state (browser.eval is for assertions only)

    func evalValue(
        _ script: String,
        surfaceID: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Any? {
        let result = try socketResult(
            method: "browser.eval",
            params: ["surface_id": surfaceID, "script": script],
            responseTimeout: 15.0,
            file: file,
            line: line
        )
        return result["value"]
    }

    func evalString(
        _ script: String,
        surfaceID: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        try XCTUnwrap(
            try evalValue(script, surfaceID: surfaceID, file: file, line: line) as? String,
            "Expected string from eval of: \(script)",
            file: file,
            line: line
        )
    }

    func evalBool(
        _ script: String,
        surfaceID: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Bool {
        try XCTUnwrap(
            try evalValue(script, surfaceID: surfaceID, file: file, line: line) as? Bool,
            "Expected bool from eval of: \(script)",
            file: file,
            line: line
        )
    }

    func statusText(
        surfaceID: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        try evalString(
            "document.getElementById('status').textContent",
            surfaceID: surfaceID,
            file: file,
            line: line
        )
    }

    // MARK: - Socket plumbing (mirrors AutomationSocketUITests)

    private func waitForSocketPong(timeout: TimeInterval) -> Bool {
        let ready = waitForControlSocketReady(
            pingTimeout: timeout,
            socketFileExists: {
                self.socketCandidates().contains { FileManager.default.fileExists(atPath: $0) }
            },
            pingReturnsPong: {
                for candidate in self.socketCandidates() {
                    guard FileManager.default.fileExists(atPath: candidate) else { continue }
                    if ControlSocketClient(path: candidate, responseTimeout: 1.0).sendLine("ping") == "PONG" {
                        self.socketPath = candidate
                        return true
                    }
                }
                return false
            }
        )
        if ready { return true }

        let diagnostics = loadDiagnostics()
        guard controlSocketDiagnosticsReportReady(diagnostics),
              let expectedPath = diagnostics["socketExpectedPath"],
              socketCandidates().contains(expectedPath) else {
            return false
        }
        socketPath = expectedPath
        return true
    }

    private func socketCandidates() -> [String] {
        var candidates = [socketPath, taggedSocketPath()]
        if let expectedPath = loadDiagnostics()["socketExpectedPath"], !expectedPath.isEmpty {
            candidates.append(expectedPath)
        }
        var seen = Set<String>()
        candidates.removeAll { !seen.insert($0).inserted }
        return candidates
    }

    private func taggedSocketPath() -> String {
        let slug = launchTag
            .lowercased()
            .replacingOccurrences(of: ".", with: "-")
            .replacingOccurrences(of: "_", with: "-")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return "/tmp/cmux-debug-\(slug).sock"
    }

    private func loadDiagnostics() -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: diagnosticsPath)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var diagnostics: [String: String] = [:]
        for (key, value) in object {
            diagnostics[key] = String(describing: value)
        }
        return diagnostics
    }

    private final class ControlSocketClient {
        private let path: String
        private let responseTimeout: TimeInterval

        init(path: String, responseTimeout: TimeInterval) {
            self.path = path
            self.responseTimeout = responseTimeout
        }

        func sendJSON(_ object: [String: Any]) -> [String: Any]? {
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let line = String(data: data, encoding: .utf8),
                  let response = sendLine(line),
                  let responseData = response.data(using: .utf8) else {
                return nil
            }
            return (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any]
        }

        func sendLine(_ line: String) -> String? {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }

            var timeout = timeval(
                tv_sec: Int(responseTimeout),
                tv_usec: Int32((responseTimeout - floor(responseTimeout)) * 1_000_000)
            )
            withUnsafePointer(to: &timeout) { ptr in
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            }

            var addr = sockaddr_un()
            memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
            addr.sun_family = sa_family_t(AF_UNIX)

            let pathBytes = Array(path.utf8CString)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            guard pathBytes.count <= maxLen else { return nil }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                for index in 0..<pathBytes.count {
                    raw[index] = pathBytes[index]
                }
            }

            let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 0
            let addrLen = socklen_t(pathOffset + pathBytes.count)
            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    Darwin.connect(fd, sockaddrPtr, addrLen)
                }
            }
            guard connected == 0 else { return nil }

            let payload = Array((line + "\n").utf8)
            let wrote = payload.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return true }
                return Darwin.write(fd, baseAddress, rawBuffer.count) == rawBuffer.count
            }
            guard wrote else { return nil }

            var buffer = [UInt8](repeating: 0, count: 4096)
            var accumulator = ""
            let deadline = Date().addingTimeInterval(responseTimeout)
            while Date() < deadline {
                let count = Darwin.read(fd, &buffer, buffer.count)
                guard count > 0 else { break }
                if let chunk = String(bytes: buffer[0..<count], encoding: .utf8) {
                    accumulator.append(chunk)
                    if let newline = accumulator.firstIndex(of: "\n") {
                        return String(accumulator[..<newline])
                    }
                }
            }
            return accumulator.isEmpty ? nil : accumulator.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
