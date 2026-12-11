import CmuxSurfaceCatalogModel
import Foundation
import CmuxControlSocket
import CmuxFoundation
import CmuxSettings
import CoreFoundation
import CryptoKit
import Darwin
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Security)
import Security
#endif

#if os(macOS)
@_silgen_name("csops_audittoken")
private func cmuxCLICodeSigningOperationsForAuditToken(
    _ processID: pid_t,
    _ operation: UInt32,
    _ destination: UnsafeMutableRawPointer?,
    _ destinationSize: Int,
    _ auditToken: UnsafeMutableRawPointer?
) -> Int32
#endif

struct WindowInfo {
    let index: Int
    let id: String
    let key: Bool
    let selectedWorkspaceId: String?
    let workspaceCount: Int
}
struct NotificationInfo {
    let id: String
    let workspaceId: String
    let surfaceId: String?
    let isRead: Bool
    let title: String
    let subtitle: String
    let body: String
    let createdAt: String?
    let tabTitle: String?
}
enum CLIIDFormat: String {
    case refs
    case uuids
    case both

    static func parse(_ raw: String?) throws -> CLIIDFormat? {
        guard let raw else { return nil }
        guard let parsed = CLIIDFormat(rawValue: raw.lowercased()) else {
            throw CLIError(message: "--id-format must be one of: refs, uuids, both")
        }
        return parsed
    }
}

private enum TopSortKey: Equatable {
    case cpu
    case memory
    case proc
}

private enum TopTextFormat: Equatable {
    case tree
    case tsv
}

enum SocketPasswordResolver {
    private static let service = "com.cmuxterm.app.socket-control"
    private static let account = "local-socket-password"

    static func resolve(explicit: String?, socketPath: String) -> String? {
        if let explicit = normalized(explicit) {
            return explicit
        }
        if let env = normalized(ProcessInfo.processInfo.environment["CMUX_SOCKET_PASSWORD"]) {
            return env
        }
        if let filePassword = loadFromFile() {
            return filePassword
        }
        return loadFromKeychain(socketPath: socketPath)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .newlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func loadFromFile() -> String? {
        // Resolve through the shared store so the CLI reads the exact path the app
        // writes — the non-TCC cmux state directory, not Application Support
        // (https://github.com/manaflow-ai/cmux/issues/5146). The CLI is a
        // composition root, so it names the concrete `FileManager.default` here.
        guard let passwordURL = SocketControlPasswordStore.defaultPasswordFileURL(fileManager: .default) else {
            return nil
        }
        guard let data = try? Data(contentsOf: passwordURL) else {
            return nil
        }
        guard let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return normalized(value)
    }

    static func keychainServices(
        socketPath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        guard let scope = keychainScope(socketPath: socketPath, environment: environment) else {
            return [service]
        }
        return ["\(service).\(scope)", service]
    }

    private static func keychainScope(
        socketPath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let tag = normalized(environment["CMUX_TAG"]) {
            let scoped = sanitizeScope(tag)
            if !scoped.isEmpty {
                return scoped
            }
        }

        let candidate = URL(fileURLWithPath: socketPath).lastPathComponent
        let prefixes = ["cmux-debug-", "cmux-"]
        for prefix in prefixes {
            guard candidate.hasPrefix(prefix), candidate.hasSuffix(".sock") else { continue }
            let start = candidate.index(candidate.startIndex, offsetBy: prefix.count)
            let end = candidate.index(candidate.endIndex, offsetBy: -".sock".count)
            guard start < end else { continue }
            let rawScope = String(candidate[start..<end])
            let scoped = sanitizeScope(rawScope)
            if !scoped.isEmpty {
                return scoped
            }
        }
        return nil
    }

    private static func sanitizeScope(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        let mappedScalars = lowered.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "."
        }
        var normalizedScope = String(mappedScalars)
        normalizedScope = normalizedScope.replacingOccurrences(
            of: "\\.+",
            with: ".",
            options: .regularExpression
        )
        normalizedScope = normalizedScope.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return normalizedScope
    }

    private static func loadFromKeychain(socketPath: String) -> String? {
        for service in keychainServices(socketPath: socketPath) {
            let authContext = LAContext()
            authContext.interactionNotAllowed = true
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                // Never trigger keychain UI from CLI commands; fail fast instead.
                kSecUseAuthenticationContext as String: authContext,
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound || status == errSecInteractionNotAllowed || status == errSecAuthFailed {
                continue
            }
            guard status == errSecSuccess else {
                continue
            }
            guard let data = result as? Data,
                  let password = String(data: data, encoding: .utf8) else {
                continue
            }
            return password
        }
        return nil
    }
}

final class SocketClient {
    private struct RelayEndpoint {
        let host: String
        let port: UInt16
    }

    private struct SocketConnectError: Error, CustomStringConvertible {
        let targetDescription: String
        let errnoValue: Int32

        var description: String {
            "Failed to connect to \(targetDescription) (\(String(cString: strerror(errnoValue))), errno \(errnoValue))"
        }
    }

    private struct RelayCredentials {
        let relayID: String
        let relayToken: Data
    }

    private let path: String
    private(set) var socketFD: Int32 = -1
    private var streamReadBuffer = Data()
    private var lastConfiguredReceiveTimeout: TimeInterval?
    private var lastOperationTelemetry: CLISocketOperationTelemetry.State?
    private var authenticationPassword: String?
    /// Whether ``configureAuthentication(password:)`` ran, so a resolved
    /// "no password" is distinguishable from one never resolved.
    private(set) var hasConfiguredAuthentication = false
    private var authenticationInProgress = false
    private var socketAuthenticated = false
    private static let defaultResponseTimeoutSeconds: TimeInterval = 15.0
    private static let multilineResponseIdleTimeoutSeconds: TimeInterval = 0.12
    private static let receiveTimeoutReconfigurationToleranceSeconds: TimeInterval = 0.001
    private static let maxSocketTimeoutSeconds: TimeInterval = 9_007_199_254_740_991
    private static let connectRetryDeadline: TimeInterval = 0.35
    private static let connectRetryIntervalMicros: useconds_t = 25_000
    static let responseTimeoutSeconds: TimeInterval = {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC"],
           let seconds = Double(raw),
           seconds.isFinite,
           seconds > 0 {
            return seconds
        }
        return defaultResponseTimeoutSeconds
    }()

    private static func isCompleteSingleLineResponse(_ data: Data) -> Bool {
        guard data.contains(UInt8(0x0A)),
              let response = String(data: data, encoding: .utf8) else {
            return false
        }
        let normalized = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !normalized.contains("\n") else {
            return false
        }

        if normalized == "OK" ||
            normalized == "PONG" ||
            normalized.hasPrefix("OK ") ||
            normalized.hasPrefix("ERROR:") {
            return true
        }

        if let jsonData = normalized.data(using: .utf8), (try? JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed])) != nil {
            return true
        }

        return false
    }

    init(path: String) {
        self.path = path
    }

    var socketPath: String {
        path
    }

    var isRelayBacked: Bool {
        relayEndpoint != nil
    }

    func connectionAppearsOpen() -> Bool {
        if relayEndpoint != nil, socketFD < 0 {
            do {
                try connect()
            } catch {
                return false
            }
        }
        guard socketFD >= 0 else { return false }
        while true {
            var descriptor = pollfd(
                fd: socketFD,
                events: Int16(POLLIN | POLLHUP | POLLERR),
                revents: 0
            )
            let ready = Darwin.poll(&descriptor, 1, 0)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            let terminalEvents = Int16(POLLHUP | POLLERR | POLLNVAL)
            return descriptor.revents & terminalEvents == 0
        }
    }

    /// The pid of the process listening on the control socket (the cmux app),
    /// resolved locally via LOCAL_PEERPID. The tmux shim reports this as
    /// `#{pid}`: tmux server identity probes need a process that stays alive
    /// for the session, and the app owns the socket the shim speaks to. Nil
    /// for relay endpoints, where no local process owns the far end, or when
    /// the kernel lookup fails.
    var serverProcessID: pid_t? {
        guard relayEndpoint == nil else { return nil }
        guard socketFD >= 0 else { return nil }
        return SocketTransport().peerProcessID(of: socketFD)
    }

    func operationTelemetryContext() -> [String: Any] {
        lastOperationTelemetry?.context() ?? [:]
    }

    func hasUnfinishedOperationTelemetry() -> Bool { lastOperationTelemetry.map { $0.phase != .completed } ?? false }

    private var relayEndpoint: RelayEndpoint? {
        Self.parseRelayEndpoint(path)
    }

    private static func trimmedEnvValue(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func socketTimeval(for timeout: TimeInterval) -> timeval {
        let sanitizedTimeout = timeout.isFinite ? timeout : defaultResponseTimeoutSeconds
        let clampedTimeout = min(max(sanitizedTimeout, 0.01), maxSocketTimeoutSeconds)
        let seconds = floor(clampedTimeout)
        let microseconds = min(
            max(Int((clampedTimeout - seconds) * 1_000_000), 0),
            999_999
        )
        return timeval(
            tv_sec: Int(seconds),
            tv_usec: __darwin_suseconds_t(microseconds)
        )
    }

    private func recordOperation(_ operation: CLISocketOperationTelemetry.State) {
        lastOperationTelemetry = operation
    }

    func connect() throws {
        try connectWithRetry(deadline: nil)
    }

    /// Connects with a short establishment retry window and an optional
    /// absolute deadline for the remaining operation.
    func connect(deadline: Date) throws {
        try connectWithRetry(deadline: deadline)
    }

    private func connectWithRetry(deadline: Date?) throws {
        if socketFD >= 0 { return }
        let retryDeadline = min(
            deadline ?? .distantFuture,
            Date.now.addingTimeInterval(Self.connectRetryDeadline)
        )
        while true {
            do {
                if let deadline {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else {
                        throw CLIError(message: "Socket connection deadline exceeded")
                    }
                    try connectOnce(
                        responseTimeout: remaining,
                        deadline: deadline,
                        connectionDeadline: retryDeadline
                    )
                } else {
                    // Relay TCP establishment must honor the short retry
                    // budget; relay authentication keeps its normal response
                    // deadline after the connection is established.
                    try connectOnce(connectionDeadline: retryDeadline)
                }
                return
            } catch {
                guard Self.shouldRetryConnect(error), Date.now < retryDeadline else {
                    throw error
                }
                usleep(Self.connectRetryIntervalMicros)
            }
        }
    }

    func connectWithoutRetry(responseTimeout: TimeInterval? = nil) throws {
        if socketFD >= 0 { return }
        let deadline = responseTimeout.map { Date.now.addingTimeInterval($0) }
        try connectOnce(responseTimeout: responseTimeout, deadline: deadline)
    }

    func close() {
        if socketFD >= 0 {
            Darwin.close(socketFD)
            socketFD = -1
        }
        streamReadBuffer.removeAll(keepingCapacity: true)
        lastConfiguredReceiveTimeout = nil
        socketAuthenticated = false
    }

    func configureAuthentication(password: String?) {
        authenticationPassword = password
        hasConfiguredAuthentication = true
        socketAuthenticated = password == nil
    }

    /// The password ``configureAuthentication(password:)`` installed, for a
    /// second connection to the same socket that must not resolve it again.
    var configuredAuthenticationPassword: String? {
        authenticationPassword
    }

    func authenticateIfNeeded(
        responseTimeout: TimeInterval?,
        deadline: Date?
    ) throws {
        guard !socketAuthenticated, !authenticationInProgress else { return }
        guard let authenticationPassword else {
            socketAuthenticated = true
            return
        }
        authenticationInProgress = true
        defer { authenticationInProgress = false }
        let authResponse = try send(
            command: "auth \(authenticationPassword)",
            responseTimeout: responseTimeout,
            deadline: deadline
        )
        if authResponse.hasPrefix("ERROR:"),
           !authResponse.contains("Unknown command 'auth'") {
            throw CLIError(message: authResponse)
        }
        socketAuthenticated = true
    }

    func send(
        command: String,
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil,
        includeCapability: Bool = true,
        capabilityEnvironment: [String: String]? = nil,
        waitUntilCompletion: Bool = false
    ) throws -> String {
        let requestedResponseTimeout = responseTimeout ?? Self.responseTimeoutSeconds
        let relativeDeadline = Date.now.addingTimeInterval(requestedResponseTimeout)
        let operationDeadline = deadline.map { min($0, relativeDeadline) } ?? relativeDeadline
        if relayEndpoint != nil, socketFD < 0 {
            try connect(deadline: operationDeadline)
        } else if socketFD < 0 {
            try connect(deadline: operationDeadline)
        }
        guard socketFD >= 0 else { throw CLIError(message: "Not connected") }
        try authenticateIfNeeded(responseTimeout: responseTimeout, deadline: deadline)
        var operationCompleted = false
        defer {
            if !operationCompleted {
                // A timed-out/failed request may have a delayed reply queued
                // on this stream. Close it so the next hook command cannot
                // mistake that reply for its own response.
                close()
            }
        }
        let shouldCloseAfterSend = relayEndpoint != nil && !authenticationInProgress
        defer {
            if shouldCloseAfterSend {
                close()
            }
        }

        func boundedTimeout(_ timeout: TimeInterval, until limit: Date?) throws -> TimeInterval {
            guard let limit else { return timeout }
            let remaining = limit.timeIntervalSinceNow
            guard remaining > 0 else {
                throw CLIError(message: "Command timed out")
            }
            return min(timeout, remaining)
        }

        let initialResponseTimeout = try boundedTimeout(requestedResponseTimeout, until: operationDeadline)
        try configureResponseReceiveTimeout(initialResponseTimeout)
        _ = try? configureSocketWriteSafety(initialResponseTimeout)
        var operation = CLISocketOperationTelemetry.State(
            name: CLISocketOperationTelemetry.operationName(for: command),
            timeout: initialResponseTimeout,
            startedAt: Date(),
            phase: .writeRequest
        )
        recordOperation(operation)

        let automationCommand = Self.automationEnvelopeCommand(command)
        let capabilityCommand = includeCapability
            ? capabilityWrappedCommand(
                automationCommand,
                environment: capabilityEnvironment ?? ProcessInfo.processInfo.environment
            )
            : automationCommand
        guard let payload = SocketCommandLine.framedLine(for: capabilityCommand) else {
            throw CLIError(message: "Rejected socket command containing line-terminator characters")
        }
        try writeAllNonBlocking(
            Data(payload.utf8),
            deadline: operationDeadline,
            timeoutMessage: "Command timed out",
            failureMessage: "Failed to write to socket"
        )

        var data = Data()
        var sawNewline = false
        var receivedCompleteResponse = false

        // Only operations with their own lifecycle deadline opt in. Connecting,
        // authenticating and writing remain bounded, and an explicit deadline
        // still caps the response wait.
        let responseDeadline = waitUntilCompletion ? deadline : operationDeadline

        while true {
            let phaseTimeout = sawNewline ? Self.multilineResponseIdleTimeoutSeconds : initialResponseTimeout
            let currentTimeout = try boundedTimeout(phaseTimeout, until: responseDeadline)
            operation.phase = sawNewline ? .readMultilineResponse : .waitForResponse
            operation.sawNewline = sawNewline
            operation.timeout = currentTimeout
            recordOperation(operation)
            try configureResponseReceiveTimeout(currentTimeout)

            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(socketFD, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if sawNewline {
                        receivedCompleteResponse = true
                        break
                    }
                    if waitUntilCompletion {
                        continue
                    }
                    throw CLIError(message: "Command timed out")
                }
                throw CLIError(message: "Socket read error")
            }
            if count == 0 {
                operation.sawNewline = sawNewline
                recordOperation(operation)
                if data.isEmpty {
                    throw CLIError(message: "Socket closed before reply")
                }
                if !sawNewline {
                    throw CLIError(message: "Socket closed before complete reply")
                }
                receivedCompleteResponse = true
                break
            }
            data.append(buffer, count: count)
            operation.bytesRead += count
            if data.contains(UInt8(0x0A)) {
                sawNewline = true
                if Self.isCompleteSingleLineResponse(data) {
                    receivedCompleteResponse = true
                    break
                }
            }
        }

        operation.sawNewline = sawNewline
        if receivedCompleteResponse {
            operation.phase = .completed
        }
        recordOperation(operation)

        guard var response = String(data: data, encoding: .utf8) else {
            throw CLIError(message: "Invalid UTF-8 response")
        }
        if response.hasSuffix("\n") {
            response.removeLast()
        }
        operationCompleted = true
        return response
    }

    /// Sends one bounded newline frame and requires the peer to close without
    /// sending any byte after the response newline.
    func sendSingleFrame(
        command: String,
        responseTimeout: TimeInterval,
        maximumRawBytes: Int
    ) throws -> String {
        guard maximumRawBytes > 1,
              !command.utf8.contains(0x0A),
              !command.utf8.contains(0x0D) else {
            throw CLIError(message: "Invalid socket frame")
        }
        let payload = Data((command + "\n").utf8)
        guard payload.count <= maximumRawBytes else {
            throw CLIError(message: "Socket frame is too large")
        }
        let deadline = Date.now.addingTimeInterval(responseTimeout)
        if relayEndpoint != nil, socketFD < 0 {
            try connect(deadline: deadline)
        }
        guard socketFD >= 0 else { throw CLIError(message: "Not connected") }

        try configureResponseReceiveTimeout(responseTimeout)
        _ = try? configureSocketWriteSafety(responseTimeout)
        var operation = CLISocketOperationTelemetry.State(
            name: CLISocketOperationTelemetry.operationName(for: command),
            timeout: responseTimeout,
            startedAt: Date(),
            phase: .writeRequest
        )
        recordOperation(operation)
        try writeAllNonBlocking(
            payload,
            deadline: deadline,
            timeoutMessage: "Command timed out",
            failureMessage: "Failed to write to socket"
        )

        var response = Data()
        var sawNewline = false
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw CLIError(message: "Command timed out")
            }
            operation.phase = .waitForResponse
            operation.sawNewline = sawNewline
            operation.timeout = remaining
            recordOperation(operation)
            try configureResponseReceiveTimeout(remaining)
            let readCapacity = max(
                1,
                min(1024, maximumRawBytes + 1 - response.count)
            )
            var buffer = [UInt8](repeating: 0, count: readCapacity)
            let count = Darwin.read(socketFD, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw CLIError(message: "Command timed out")
                }
                throw CLIError(message: "Socket read error")
            }
            if count == 0 { break }
            operation.bytesRead += count
            for byte in buffer.prefix(count) {
                guard !sawNewline else {
                    throw CLIError(message: "Invalid socket frame")
                }
                response.append(byte)
                guard response.count <= maximumRawBytes else {
                    throw CLIError(message: "Socket frame is too large")
                }
                if byte == 0x0A {
                    sawNewline = true
                }
            }
        }

        guard sawNewline,
              response.last == 0x0A,
              let decoded = String(
                  data: Data(response.dropLast()),
                  encoding: .utf8
              ) else {
            throw CLIError(message: "Invalid socket frame")
        }
        operation.phase = .completed
        operation.sawNewline = true
        recordOperation(operation)
        return decoded
    }

    private static func automationEnvelopeCommand(_ command: String) -> String {
        guard !command.hasPrefix("__cmux_automation_origin "),
              let ruleID = ProcessInfo.processInfo.environment["CMUX_AUTOMATION_RULE_ID"],
              !ruleID.isEmpty else {
            return command
        }
        let origin = automationOriginPayload(ruleID: ruleID)
        guard let data = try? JSONSerialization.data(withJSONObject: origin, options: []),
              let encoded = String(data: data, encoding: .utf8) else {
            return command
        }
        return "__cmux_automation_origin \(Data(encoded.utf8).base64EncodedString()) \(command)"
    }

    /// Builds the automation-origin envelope shared by v1 and v2 requests.
    static func automationOriginPayload(ruleID: String) -> [String: Any] {
        let rawChain = ProcessInfo.processInfo.environment["CMUX_AUTOMATION_CHAIN"] ?? ruleID
        let chain: [String]
        if let data = rawChain.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? [String] {
            chain = decoded.filter { !$0.isEmpty }
        } else {
            chain = rawChain.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        }
        return [
            "rule_id": ruleID,
            "chain": chain.isEmpty ? [ruleID] : chain
        ]
    }

    func sendOneWay(command: String, writeTimeout: TimeInterval) throws {
        if relayEndpoint != nil, socketFD < 0 {
            try connect()
        }
        guard socketFD >= 0 else { throw CLIError(message: "Not connected") }
        let shouldCloseAfterSend = relayEndpoint != nil

        try configureSocketWriteSafety(writeTimeout)
        var operation = CLISocketOperationTelemetry.State(
            name: CLISocketOperationTelemetry.operationName(for: command),
            timeout: writeTimeout,
            startedAt: Date(),
            phase: .writeRequest
        )
        recordOperation(operation)

        guard let oneWayPayload = SocketCommandLine.framedLine(
            for: capabilityWrappedCommand(Self.automationEnvelopeCommand(command))
        ) else {
            throw CLIError(message: "Rejected socket command containing line-terminator characters")
        }
        do {
            try writeAllNonBlocking(
                Data(oneWayPayload.utf8),
                deadline: Date.now.addingTimeInterval(writeTimeout),
                timeoutMessage: "Command timed out",
                failureMessage: "Failed to write to socket"
            )
        } catch {
            close()
            throw error
        }
        operation.phase = .completed
        recordOperation(operation)
        if shouldCloseAfterSend {
            close()
        } else {
            if (try? configureSocketWriteSafety(Self.responseTimeoutSeconds)) == nil {
                close()
            }
        }
    }

    private func connectOnce(
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil,
        connectionDeadline: Date? = nil
    ) throws {
        if let relayEndpoint {
            try connectToRelay(
                endpoint: relayEndpoint,
                responseTimeout: responseTimeout,
                deadline: deadline,
                connectionDeadline: connectionDeadline
            )
            return
        }

        // Verify socket is owned by the current user to prevent fake-socket attacks.
        // lstat first so a link someone else planted is never followed; a link
        // this user owns is followed to its socket. Neither check can see a
        // swap between here and connect, so the listener's credentials are
        // checked again once connected.
        func inspectionFailure() -> CLIError {
            let failureKind: CLIError.SocketFailureKind = errno == ENOENT
                ? .pathMissing
                : .pathInspectionFailed
            return CLIError(
                message: "Socket not found at \(path)",
                socketFailureKind: failureKind
            )
        }
        var st = stat()
        guard lstat(path, &st) == 0 else { throw inspectionFailure() }
        if (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) {
            guard st.st_uid == geteuid() else {
                throw CLIError(
                    message: "Socket link at \(path) is not owned by the current user — refusing to connect",
                    socketFailureKind: .pathOwnershipConflict
                )
            }
            guard stat(path, &st) == 0 else { throw inspectionFailure() }
        }
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else {
            throw CLIError(
                message: "Path exists at \(path) but is not a Unix socket",
                socketFailureKind: .pathTypeConflict
            )
        }
        guard st.st_uid == geteuid() else {
            throw CLIError(
                message: "Socket at \(path) is not owned by the current user — refusing to connect",
                socketFailureKind: .pathOwnershipConflict
            )
        }

        socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        if socketFD < 0 {
            throw CLIError(message: "Failed to create socket")
        }
        do {
            let timeout = responseTimeout ?? Self.responseTimeoutSeconds
            try configureSocketWriteSafety(timeout)
            try configureReceiveTimeout(timeout)
        } catch {
            close()
            throw error
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLength = MemoryLayout.size(ofValue: addr.sun_path)
        path.withCString { ptr in
            withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                let buf = UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self)
                strncpy(buf, ptr, maxLength - 1)
            }
        }

        let connectErrno: Int32
        if let deadline {
            connectErrno = connectSocket(deadline: deadline) {
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                        Darwin.connect(socketFD, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
            }
        } else {
            let result = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    Darwin.connect(socketFD, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            connectErrno = result == 0 ? 0 : errno
        }
        if connectErrno == 0 {
            // Nothing, including the socket password, is written until the
            // process listening on the other end is known to run as this user.
            guard UnixSocketPeerCheck().isTrustedPeer(socketFD) else {
                close()
                throw CLIError(
                    message: "Socket at \(path) is served by another user — refusing to connect",
                    socketFailureKind: .pathOwnershipConflict
                )
            }
            return
        }

        // Use the full cleanup, not a bare descriptor close: a retry must not
        // inherit lastConfiguredReceiveTimeout from the failed socket, or the
        // next connect would skip SO_RCVTIMEO on the fresh descriptor.
        close()
        throw SocketConnectError(
            targetDescription: "socket at \(path)",
            errnoValue: connectErrno
        )
    }

    static func shouldRetryConnect(_ error: Error) -> Bool {
        guard let error = error as? SocketConnectError else {
            return false
        }
        switch error.errnoValue {
        case ECONNREFUSED, ENOENT, EAGAIN, EWOULDBLOCK:
            return true
        default:
            return false
        }
    }

    private static func parseRelayEndpoint(_ raw: String) -> RelayEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/") else {
            return nil
        }
        let components = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 2,
              let port = UInt16(components[1]),
              port > 0 else {
            return nil
        }
        let host = String(components[0]).lowercased()
        guard host == "127.0.0.1" || host == "localhost" else {
            return nil
        }
        return RelayEndpoint(host: host == "localhost" ? "127.0.0.1" : host, port: port)
    }

    private static func relayCredentials(for endpoint: RelayEndpoint) throws -> RelayCredentials {
        let environment = ProcessInfo.processInfo.environment
        if let relayID = trimmedEnvValue(environment["CMUX_RELAY_ID"]),
           let relayTokenHex = trimmedEnvValue(environment["CMUX_RELAY_TOKEN"]),
           let relayToken = Data(relayHex: relayTokenHex) {
            return RelayCredentials(relayID: relayID, relayToken: relayToken)
        }

        let authURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".cmux/relay/\(endpoint.port).auth", isDirectory: false)
        guard let authData = try? Data(contentsOf: authURL),
              let authObject = try? JSONSerialization.jsonObject(with: authData) as? [String: Any],
              let relayID = trimmedEnvValue(authObject["relay_id"] as? String),
              let relayTokenHex = trimmedEnvValue(authObject["relay_token"] as? String),
              let relayToken = Data(relayHex: relayTokenHex) else {
            throw CLIError(message: "Missing relay auth metadata for \(endpoint.host):\(endpoint.port)")
        }

        return RelayCredentials(relayID: relayID, relayToken: relayToken)
    }

    private func connectToRelay(
        endpoint: RelayEndpoint,
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil,
        connectionDeadline: Date? = nil
    ) throws {
        let operationDeadline = deadline
            ?? Date.now.addingTimeInterval(responseTimeout ?? Self.responseTimeoutSeconds)
        let credentials = try Self.relayCredentials(for: endpoint)
        let timeout = try remainingSocketTimeout(
            responseTimeout: responseTimeout,
            deadline: operationDeadline
        )
        let socketConnectDeadline = min(
            connectionDeadline ?? operationDeadline,
            operationDeadline
        )

        socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            throw CLIError(message: "Failed to create relay socket")
        }
        do {
            try configureSocketWriteSafety(timeout)
            try configureReceiveTimeout(timeout)
        } catch {
            close()
            throw error
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = endpoint.port.bigEndian
        let parsedAddress = withUnsafeMutablePointer(to: &address.sin_addr) { pointer in
            endpoint.host.withCString { hostPointer in
                inet_pton(AF_INET, hostPointer, pointer)
            }
        }
        guard parsedAddress == 1 else {
            close()
            throw CLIError(message: "Invalid relay endpoint \(endpoint.host):\(endpoint.port)")
        }

        let connectErrno = connectSocket(deadline: socketConnectDeadline) {
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    Darwin.connect(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.stride))
                }
            }
        }
        if connectErrno != 0 {
            close()
            throw SocketConnectError(
                targetDescription: "relay at \(endpoint.host):\(endpoint.port)",
                errnoValue: connectErrno
            )
        }

        do {
            try authenticateRelay(
                credentials: credentials,
                responseTimeout: timeout,
                deadline: operationDeadline
            )
        } catch {
            close()
            throw error
        }
    }

    private func connectSocket(deadline: Date, operation: () -> Int32) -> Int32 {
        let originalFlags = fcntl(socketFD, F_GETFL, 0)
        guard originalFlags >= 0 else { return errno }
        guard fcntl(socketFD, F_SETFL, originalFlags | O_NONBLOCK) == 0 else {
            return errno
        }
        defer {
            if socketFD >= 0 {
                _ = fcntl(socketFD, F_SETFL, originalFlags)
            }
        }

        let result = operation()
        if result == 0 { return 0 }
        let connectErrno = errno
        guard connectErrno == EINPROGRESS
            || connectErrno == EALREADY
            || connectErrno == EAGAIN
            || connectErrno == EWOULDBLOCK
        else {
            return connectErrno
        }

        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return ETIMEDOUT }
            var descriptor = pollfd(fd: socketFD, events: Int16(POLLOUT), revents: 0)
            let timeoutMillis = min(max(Int(ceil(remaining * 1_000)), 0), Int(Int32.max))
            let ready = Darwin.poll(&descriptor, 1, Int32(timeoutMillis))
            if ready < 0 {
                if errno == EINTR { continue }
                return errno
            }
            guard ready > 0 else { return ETIMEDOUT }

            var socketError: Int32 = 0
            var socketErrorLength = socklen_t(MemoryLayout<Int32>.size)
            let errorResult = withUnsafeMutablePointer(to: &socketError) { pointer in
                getsockopt(socketFD, SOL_SOCKET, SO_ERROR, pointer, &socketErrorLength)
            }
            return errorResult == 0 ? socketError : errno
        }
    }

    private func authenticateRelay(
        credentials: RelayCredentials,
        responseTimeout: TimeInterval,
        deadline: Date
    ) throws {
        let handshake = RemoteRelayClientHandshake(
            relayID: credentials.relayID,
            relayToken: credentials.relayToken
        )
        do {
            try handshake.perform(
                readLine: {
                    try readLine(responseTimeout: responseTimeout, deadline: deadline)
                },
                writeLine: { line in
                    try configureSocketWriteSafety(remainingSocketTimeout(
                        responseTimeout: responseTimeout,
                        deadline: deadline
                    ))
                    try writeAllNonBlocking(
                        line,
                        deadline: deadline,
                        timeoutMessage: "Relay command timed out",
                        failureMessage: "Failed to write to relay socket"
                    )
                }
            )
        } catch let failure as RemoteRelayClientHandshake.Failure {
            throw CLIError(message: Self.relayHandshakeFailureMessage(failure))
        }
    }

    private static func relayHandshakeFailureMessage(
        _ failure: RemoteRelayClientHandshake.Failure
    ) -> String {
        switch failure {
        case .invalidChallenge:
            return "Invalid relay authentication challenge"
        case .rejected:
            return "Relay authentication failed"
        case .relayNotProven:
            return "Relay did not prove it holds the relay token; reconnect this SSH workspace"
        case .nonceUnavailable:
            return "Failed to create relay authentication nonce"
        }
    }

    private func remainingSocketTimeout(
        responseTimeout: TimeInterval?,
        deadline: Date?
    ) throws -> TimeInterval {
        guard let deadline else {
            return responseTimeout ?? Self.responseTimeoutSeconds
        }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            throw CLIError(message: "Socket connection deadline exceeded")
        }
        return min(responseTimeout ?? Self.responseTimeoutSeconds, remaining)
    }

    private func writeAll(
        _ data: Data,
        timeoutMessage: String,
        failureMessage: String,
        deadline: Date? = nil
    ) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            var offset = 0
            while offset < data.count {
                if let deadline {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else {
                        close()
                        throw CLIError(message: timeoutMessage)
                    }
                    try configureSocketWriteSafety(remaining)
                }
                let written = Darwin.write(socketFD, baseAddress.advanced(by: offset), data.count - offset)
                if written < 0 {
                    let errorCode = errno
                    if errorCode == EINTR {
                        continue
                    }
                    close()
                    if errorCode == EAGAIN || errorCode == EWOULDBLOCK || errorCode == ETIMEDOUT {
                        throw CLIError(message: timeoutMessage)
                    }
                    let reason = String(cString: strerror(errorCode))
                    throw CLIError(
                        message: "\(failureMessage) (\(reason), errno \(errorCode))"
                    )
                }
                if written == 0 {
                    close()
                    throw CLIError(message: failureMessage)
                }
                offset += written
            }
        }
    }

    private func writeAllNonBlocking(
        _ data: Data,
        deadline: Date,
        timeoutMessage: String,
        failureMessage: String
    ) throws {
        let originalFlags = fcntl(socketFD, F_GETFL, 0)
        guard originalFlags >= 0 else {
            throw CLIError(message: failureMessage)
        }
        guard fcntl(socketFD, F_SETFL, originalFlags | O_NONBLOCK) == 0 else {
            throw CLIError(message: failureMessage)
        }
        defer {
            if socketFD >= 0 {
                _ = fcntl(socketFD, F_SETFL, originalFlags)
            }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            var offset = 0
            while offset < data.count {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else {
                    close()
                    throw CLIError(message: timeoutMessage)
                }

                var descriptor = pollfd(fd: socketFD, events: Int16(POLLOUT), revents: 0)
                let timeoutMillis = min(max(Int(ceil(remaining * 1000)), 0), Int(Int32.max))
                let ready = Darwin.poll(&descriptor, 1, Int32(timeoutMillis))
                if ready < 0 {
                    let errorCode = errno
                    if errorCode == EINTR { continue }
                    close()
                    let reason = String(cString: strerror(errorCode))
                    throw CLIError(message: "\(failureMessage) (\(reason), errno \(errorCode))")
                }
                if ready == 0 {
                    close()
                    throw CLIError(message: timeoutMessage)
                }
                if descriptor.revents & Int16(POLLNVAL) != 0 {
                    close()
                    let message = String(format: String(localized: "cli.socket.error.failedToWriteWithErrno", defaultValue: "Failed to write to socket (%1$@, errno %2$d)"), String(cString: strerror(EBADF)), EBADF); throw CLIError(message: message)
                }
                // Let a protected write resolve HUP/ERR to errno for telemetry.
                guard descriptor.revents & Int16(POLLOUT | POLLHUP | POLLERR) != 0 else {
                    continue
                }

                let written = Darwin.write(socketFD, baseAddress.advanced(by: offset), data.count - offset)
                if written < 0 {
                    let errorCode = errno
                    if errorCode == EINTR || errorCode == EAGAIN || errorCode == EWOULDBLOCK {
                        continue
                    }
                    close()
                    if errorCode == ETIMEDOUT {
                        throw CLIError(message: timeoutMessage)
                    }
                    let reason = String(cString: strerror(errorCode))
                    throw CLIError(message: "\(failureMessage) (\(reason), errno \(errorCode))")
                }
                if written == 0 {
                    close()
                    throw CLIError(message: failureMessage)
                }
                offset += written
            }
        }
    }

    func configureSocketWriteSafety(_ timeout: TimeInterval) throws {
        var interval = Self.socketTimeval(for: timeout)
        let sendTimeoutResult = withUnsafePointer(to: &interval) { ptr in
            setsockopt(
                socketFD,
                SOL_SOCKET,
                SO_SNDTIMEO,
                ptr,
                socklen_t(MemoryLayout<timeval>.size)
            )
        }
        guard sendTimeoutResult == 0 else {
            throw CLIError(message: "Failed to configure socket write timeout")
        }

#if os(macOS)
        var noSigPipe: Int32 = 1
        let noSigPipeResult = withUnsafePointer(to: &noSigPipe) { ptr in
            setsockopt(
                socketFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                ptr,
                socklen_t(MemoryLayout<Int32>.size)
            )
        }
        guard noSigPipeResult == 0 else {
            throw CLIError(message: "Failed to disable SIGPIPE on socket")
        }
#endif
    }

    private func readLine(
        maxBytes: Int = 16 * 1024,
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil
    ) throws -> String {
        var data = Data()

        while data.count < maxBytes {
            let timeout: TimeInterval
            if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else {
                    throw CLIError(message: "Relay command timed out")
                }
                timeout = min(responseTimeout ?? Self.responseTimeoutSeconds, remaining)
            } else {
                timeout = responseTimeout ?? Self.responseTimeoutSeconds
            }
            try configureReceiveTimeout(timeout)

            var byte: UInt8 = 0
            let count = Darwin.read(socketFD, &byte, 1)
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw CLIError(message: "Relay command timed out")
                }
                throw CLIError(message: "Relay socket read error")
            }
            if count == 0 {
                break
            }
            if byte == 0x0A {
                break
            }
            data.append(byte)
        }

        guard !data.isEmpty else {
            throw CLIError(message: "Unexpected EOF from relay")
        }
        guard let line = String(data: data, encoding: .utf8) else {
            throw CLIError(message: "Invalid UTF-8 relay response")
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func configureReceiveTimeout(_ timeout: TimeInterval) throws {
        // Skip the setsockopt entirely when the receive timeout is already
        // configured with this value: streaming callers (the events line
        // reader) re-invoke this before every read, and a redundant
        // SO_RCVTIMEO reconfiguration is pure syscall churn in the middle of
        // a replay burst (#12756).
        if let lastConfiguredReceiveTimeout,
           abs(lastConfiguredReceiveTimeout - timeout) <= Self.receiveTimeoutReconfigurationToleranceSeconds {
            return
        }
        var interval = Self.socketTimeval(for: timeout)
        let result = withUnsafePointer(to: &interval) { ptr in
            setsockopt(
                socketFD,
                SOL_SOCKET,
                SO_RCVTIMEO,
                ptr,
                socklen_t(MemoryLayout<timeval>.size)
            )
        }
        guard result == 0 else {
            let errorCode = errno
            let reason = String(cString: strerror(errorCode))
            throw CLIError(
                message: "Failed to configure socket receive timeout (\(reason), errno \(errorCode))",
                socketFailureKind: errorCode == EINVAL ? .receiveTimeoutConfiguration : nil
            )
        }
        lastConfiguredReceiveTimeout = timeout
    }

    private func configureResponseReceiveTimeout(_ timeout: TimeInterval) throws {
        if let lastConfiguredReceiveTimeout,
           abs(lastConfiguredReceiveTimeout - timeout) <= Self.receiveTimeoutReconfigurationToleranceSeconds {
            return
        }
        do {
            try configureReceiveTimeout(timeout)
        } catch {
            close()
            throw CLIError(message: String(localized:
                "cli.socket.error.socketRead",
                defaultValue: "Socket read error"
            ))
        }
    }

    func streamV2(
        method: String,
        params: [String: Any] = [:],
        deadline: Date? = nil,
        onLine: (String) throws -> Void
    ) throws {
        guard socketFD >= 0 else { throw CLIError(message: "Not connected") }
        let request: [String: Any] = [
            "id": UUID().uuidString,
            "method": method,
            "params": params
        ]
        guard let requestLine = try? ControlRequestLine.encode(request) else {
            throw CLIError(message: "Failed to encode v2 stream request")
        }

        guard let streamPayload = SocketCommandLine.framedLine(
            for: capabilityWrappedCommand(requestLine)
        ) else {
            throw CLIError(message: "Failed to encode v2 stream request")
        }
        try writeAll(
            Data(streamPayload.utf8),
            timeoutMessage: "Stream request timed out",
            failureMessage: "Failed to write stream request",
            deadline: deadline
        )

        // The server resolves this key from the enclosing app bundle. The CLI
        // executable has no catalog of its own, so use that same bundle when
        // matching the wire response before mapping it to a CLIError below.
        let localizedAccessDeniedResponse = "ERROR: " + String(
            localized: "socket.client.accessDenied",
            defaultValue: "Access denied - only processes started inside cmux can connect",
            bundle: CLIExecutableLocator.enclosingAppBundle() ?? .main
        )
        while true {
            let line = try readStreamLine(deadline: deadline)
            if let errorKind = SocketStreamErrorKind.classify(
                line: line,
                localizedAccessDeniedResponse: localizedAccessDeniedResponse
            ) {
                switch errorKind {
                case .accessDenied:
                    throw CLIError(message: String(
                        localized: "cli.events.error.connectionDenied",
                        defaultValue: "Connection to cmux was denied. Run this command from a cmux terminal or review socket access in Settings > Automation.",
                        bundle: CLIExecutableLocator.enclosingAppBundle() ?? .main
                    ))
                case .server:
                    throw CLIError(message: String(
                        localized: "cli.events.error.server",
                        defaultValue: "cmux returned an error while starting the event stream. Check the command and try again.",
                        bundle: CLIExecutableLocator.enclosingAppBundle() ?? .main
                    ))
                }
            }
            try onLine(line)
        }
    }

    private func readStreamLine(
        maxBytes: Int = 4 * 1024 * 1024,
        deadline: Date? = nil
    ) throws -> String {
        if deadline == nil {
            do {
                try configureReceiveTimeout(45)
            } catch let error as CLIError where error.socketFailureKind == .receiveTimeoutConfiguration {
                // macOS rejects SO_RCVTIMEO with EINVAL once the peer has shut
                // the socket down, e.g. right after a backlog replay (#12756).
                // Frames sent before the close are still buffered, so keep
                // reading: the reads below return them, then report
                // "Event stream closed", which --reconnect retries.
            }
        }
        while true {
            if let newlineIndex = streamReadBuffer.firstIndex(of: 0x0A) {
                let lineByteCount = streamReadBuffer.distance(
                    from: streamReadBuffer.startIndex,
                    to: newlineIndex
                )
                guard lineByteCount < maxBytes else {
                    throw CLIError(message: "Event stream frame exceeded \(maxBytes) bytes")
                }
                let lineData = streamReadBuffer[..<newlineIndex]
                guard let line = String(data: Data(lineData), encoding: .utf8) else {
                    throw CLIError(message: "Invalid UTF-8 event stream frame")
                }
                streamReadBuffer.removeSubrange(...newlineIndex)
                return line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard streamReadBuffer.count < maxBytes else {
                throw CLIError(message: "Event stream frame exceeded \(maxBytes) bytes")
            }
            if let deadline {
                try waitForReadableStream(deadline: deadline)
            }
            var chunk = [UInt8](repeating: 0, count: 8 * 1_024)
            let count = chunk.withUnsafeMutableBytes { bytes in
                Darwin.read(socketFD, bytes.baseAddress, bytes.count)
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if let deadline {
                        guard deadline.timeIntervalSinceNow > 0 else {
                            throw CLIError(message: "Event stream deadline exceeded")
                        }
                        continue
                    }
                    throw CLIError(message: "Timed out waiting for event stream frame")
                }
                throw CLIError(message: "Event stream socket read error")
            }
            if count == 0 {
                throw CLIError(message: "Event stream closed")
            }
            streamReadBuffer.append(contentsOf: chunk.prefix(count))
        }
    }

    private func waitForReadableStream(deadline: Date) throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw CLIError(message: "Event stream deadline exceeded")
            }
            var descriptor = pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0)
            let timeoutMilliseconds = min(
                max(Int(ceil(remaining * 1_000)), 0),
                Int(Int32.max)
            )
            let ready = Darwin.poll(
                &descriptor,
                1,
                Int32(timeoutMilliseconds)
            )
            if ready > 0 {
                return
            }
            if ready == 0 {
                throw CLIError(message: "Event stream deadline exceeded")
            }
            if errno != EINTR {
                throw CLIError(message: "Event stream socket read error")
            }
        }
    }
}

struct CMUXCLI {
    let args: [String]
    let initialSIGPIPEInspectionPayload: [String: Any]?

    /// Value-taking global options recognized before the command token, shared
    /// with `CMUXTermMain.firstNonGlobalArgument` so the two option lists cannot drift.
    static let valueTakingGlobalOptionNames: Set<String> = ["--socket", "--password", "--window", "--id-format"]

    private enum NotifyTargetResolution {
        case surface(
            rawSurface: String,
            workspaceID: String?,
            resolvedSurfaceID: String?,
            useTargetedDelivery: Bool
        )
        case workspace(String)
        case caller([String: Any])
    }

    /// Splits `--name=value` into its parts for the value-taking global options.
    /// Anything else, including the `--name value` form, comes back unchanged with
    /// a nil inline value, meaning the value is the argument that follows.
    static func splitGlobalOption(_ argument: String) -> (name: String, inlineValue: String?) {
        guard let equalsIndex = argument.firstIndex(of: "=") else { return (argument, nil) }
        let name = String(argument[argument.startIndex..<equalsIndex])
        guard valueTakingGlobalOptionNames.contains(name) else { return (argument, nil) }
        return (name, String(argument[argument.index(after: equalsIndex)...]))
    }

    private static let vmCreateIdempotencyTTLSeconds: TimeInterval = 10 * 60
    // Internal (not private): `vm run` in CMUXCLI+VMTransfer.swift provisions
    // pool machines with the same create timeout.
    static let vmCreateResponseTimeoutSeconds: TimeInterval = 16 * 60
    private static let vmAttachResponseTimeoutSeconds: TimeInterval = 16 * 60
    private static let sshPTYTerminalConnectedResponseTimeoutSeconds: TimeInterval = 0.5
    private static let sshPTYTerminalConnectedRetryDelaySeconds: TimeInterval = 0.1
    private static let sshPTYTerminalConnectedMaximumRetryDelaySeconds: TimeInterval = 2
    /// Restored terminals start the app and then race its listener bind. Keep
    /// the implicit restore connection alive long enough for that lifecycle,
    /// while explicit socket paths retain their immediate failure semantics.
    ///
    /// ``SocketStartupWaiter`` owns the default window and its environment
    /// override, so the CLI and the socket package cannot drift apart.
    private static let restoreSocketStartupTimeoutSeconds: TimeInterval =
        SocketClient.appStartupWaitTimeoutSeconds
    // Stable per-user slot for the pinned Cloud VM. This value is intentionally reused as
    // both the backend create idempotency key and the local daemon slot so every open,
    // reconnect, session restore, and mobile attach targets the same provider VM once
    // creation succeeds. Do not rotate it without a migration.
    private static let persistentCloudVMSlotID = "cmux-default-freestyle-sshd-v1"
    private static let persistentCloudVMWorkspaceName = "sshd"
    // Machines are requested by kind (`desktop` / `base`, VMMachineKind); the
    // backend maps the kind to whichever image its deployment supports. The CLI
    // never pins an image id unless the person passes `--image`: a pinned id
    // that drifted from the web deploy's manifest failed every create with
    // `vm_image_config_error`.
    /// `--size` spellings → memory in MB. The supported base-image ladder is
    /// 4 GB, 8 GB, 16 GB, 24 GB, 32 GB, and 64 GB of RAM, with disk sizes
    /// following each image. Disk is per machine; vCPUs and memory come from
    /// shared vCPU and RAM pools, one per resource, that the plan's active
    /// machines draw from (the server enforces both).
    private static let cloudVMSizeAliases: [String: Int] = [
        "4g": 4096, "4gb": 4096,
        "8g": 8192, "8gb": 8192,
        "16g": 16384, "16gb": 16384,
        "24g": 24576, "24gb": 24576,
        "32g": 32768, "32gb": 32768,
        "64g": 65536, "64gb": 65536,
        // Keep the prior preset parseable so scripts fail only at the server
        // validation boundary, not in the client parser.
        "20g": 20480, "20gb": 20480,
    ]
    static let claudeCodeStatusKey = "claude_code"
    static let subagentsStatusIcon = "point.3.filled.connected.trianglepath.dotted"

    static func spawnsSubagents(toolName: String?) -> Bool {
        toolName == "Task" || toolName == "Agent"
    }

    private static var allowedAgentLifecycleStatusKeys: Set<String> {
        [claudeCodeStatusKey]
    }
    init(
        args: [String],
        initialSIGPIPEInspectionPayload: [String: Any]? = nil
    ) {
        self.args = args
        self.initialSIGPIPEInspectionPayload = initialSIGPIPEInspectionPayload
    }

    private struct VMCreateIdempotencyStore: Codable {
        var records: [String: VMCreateIdempotencyRecord] = [:]
    }

    private struct VMCreateIdempotencyRecord: Codable {
        let key: String
        let createdAt: TimeInterval
    }

    private struct ActiveVMCreateIdempotency {
        let signature: String
        let key: String
    }

    private static func normalizedEnvValue(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func isCodingAgentEnvironment(_ environment: [String: String]) -> Bool {
        if let kind = normalizedEnvValue(environment["CMUX_AGENT_LAUNCH_KIND"])?.lowercased() {
            let agentKinds: Set<String> = [
                "claude",
                "codex",
                "opencode",
                "omo",
                "omx",
                "omc",
                "omp",
                "pi",
                "amp",
                "grok",
                "hermes-agent",
                "claudeteams",
                "codexteams",
            ]
            if agentKinds.contains(kind) {
                return true
            }
        }

        let directAgentKeys = [
            "CODEX_CI",
            "CODEX_THREAD_ID",
            "CODEX_SESSION_ID",
            "CODEX_SANDBOX",
            "CODEX_MANAGED_BY_BUN",
            "CLAUDECODE",
            "CLAUDE_CODE",
            "CLAUDE_CODE_ENTRYPOINT",
            "CLAUDE_CODE_SESSION_ID",
            "OPENCODE",
            "OPENCODE_PORT",
            "OPENCODE_SESSION_ID",
            "AI_AGENT",
        ]
        return directAgentKeys.contains { normalizedEnvValue(environment[$0]) != nil }
    }

    /// Focus default for a command that opens UI (a workspace, pane or file) when the
    /// caller passed neither `--focus` nor `--no-focus`. A person typing the command
    /// lands in what they opened; a coding agent or a script (no terminal on stdin or
    /// stdout) must not pull the person away from what they are typing in
    /// (cmux-socket-policy). `CMUX_FOCUS_NEW=1|0` overrides the detection.
    static func defaultFocusForUserOpen(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isInteractiveTerminal: Bool = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
    ) -> Bool {
        switch normalizedEnvValue(environment["CMUX_FOCUS_NEW"]) {
        case "1"?: return true
        case "0"?: return false
        default: return isInteractiveTerminal && !isCodingAgentEnvironment(environment)
        }
    }

    /// The help line every UI-opening command shows under its focus flags.
    static var openFocusDefaultHelp: String {
        String(
            localized: "cli.focus.defaultHelp",
            defaultValue: "Default: focus when run interactively, stay in the background when run by an agent or script."
        )
    }

    /// The focus flags and their default, for help text that has no flag list of its own.
    static var openFocusFlagsHelp: String {
        let flags = String(
            localized: "cli.help.openFocusFlags",
            defaultValue: """
            Focus:
              --focus                 Switch to the new workspace
              --no-focus              Open it in the background
            """
        )
        return "\(flags)\n  \(openFocusDefaultHelp)"
    }

    /// `--focus`, `--focus <true|false>`, `--focus=<bool>` and `--no-focus` for the
    /// commands that open UI. Returns the explicit choice (nil when none was given; the
    /// last flag wins) and the arguments without those flags. Arguments after `--` are
    /// left alone.
    func parseOpenFocusFlags(_ args: [String], command: String) throws -> (focus: Bool?, rest: [String]) {
        var focus: Bool?
        var rest: [String] = []
        var index = 0
        while index < args.count {
            if args[index] == "--" {
                rest.append(contentsOf: args[index...])
                break
            }
            if let flag = try Self.openFocusFlag(in: args, at: index, command: command) {
                focus = flag.focus
                index += flag.consumed
            } else {
                rest.append(args[index])
                index += 1
            }
        }
        return (focus, rest)
    }

    private static func focusFlagValue(_ token: String) -> Bool? {
        switch token.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }

    /// The focus flag at `args[index]` and how many tokens it used, or nil when that
    /// token is not one. For commands that walk their own arguments; the value after a
    /// bare `--focus` is taken only when it is exactly a boolean (`focusFlagValue`).
    static func openFocusFlag(in args: [String], at index: Int, command: String) throws -> (focus: Bool, consumed: Int)? {
        let arg = args[index]
        if arg == "--no-focus" { return (false, 1) }
        if arg == "--focus" {
            if index + 1 < args.count, let value = focusFlagValue(args[index + 1]) {
                return (value, 2)
            }
            return (true, 1)
        }
        guard arg.hasPrefix("--focus=") else { return nil }
        guard let value = focusFlagValue(String(arg.dropFirst("--focus=".count))) else {
            throw CLIError(message: "\(command): --focus takes true or false")
        }
        return (value, 1)
    }

    private static func vmCreateIdempotencySignature(image: String?, provider: String?, workspace: String?) -> String {
        let normalizedImage = image?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedProvider = provider?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let normalizedWorkspace = workspace?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if normalizedWorkspace.isEmpty { return "image=\(normalizedImage)\u{1f}provider=\(normalizedProvider)" }
        return "image=\(normalizedImage)\u{1f}provider=\(normalizedProvider)\u{1f}workspace=\(normalizedWorkspace)"
    }
    private static func normalizedVMProvider(_ provider: String?) throws -> String? {
        guard let trimmed = provider?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let normalized = trimmed.lowercased()
        guard normalized == "freestyle" else {
            throw CLIError(message: String(
                localized: "cli.vm.unsupportedProviderOverride",
                defaultValue: "vm: unsupported Cloud VM service override. Omit --provider and retry the same command."
            ))
        }
        return normalized
    }
    private static func isFlagToken(_ value: String) -> Bool { value.hasPrefix("-") && value != "-" }
    private static func isUnknownFlagToken(_ value: String, allowedShortFlags: Set<String> = []) -> Bool { isFlagToken(value) && !allowedShortFlags.contains(value) }
    private static func validatedVMSessionIdentifier(_ value: String?, flag: String) throws -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let safePattern = "^[A-Za-z0-9._:-]{1,200}$"
        guard trimmed.range(of: safePattern, options: .regularExpression) != nil else {
            throw CLIError(message: "\(flag) must contain only letters, numbers, dot, underscore, colon, or dash.")
        }
        return trimmed
    }

    private static func vmCreateIdempotencyStoreURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("vm-create-idempotency.json", isDirectory: false)
    }

    private static func loadVMCreateIdempotencyStore(from url: URL) -> VMCreateIdempotencyStore {
        guard let data = try? Data(contentsOf: url),
              let store = try? JSONDecoder().decode(VMCreateIdempotencyStore.self, from: data) else {
            return VMCreateIdempotencyStore()
        }
        return store
    }

    private static func saveVMCreateIdempotencyStore(_ store: VMCreateIdempotencyStore, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)
        try data.write(to: url, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func activeVMCreateIdempotency(image: String?, provider: String?, workspace: String? = nil) throws -> ActiveVMCreateIdempotency {
        let url = vmCreateIdempotencyStoreURL()
        let signature = vmCreateIdempotencySignature(image: image, provider: provider, workspace: workspace)
        let now = Date().timeIntervalSince1970
        var store = loadVMCreateIdempotencyStore(from: url)
        store.records = store.records.filter { _, record in
            !record.key.isEmpty && now - record.createdAt < vmCreateIdempotencyTTLSeconds
        }
        if let existing = store.records[signature] {
            try saveVMCreateIdempotencyStore(store, to: url)
            return ActiveVMCreateIdempotency(signature: signature, key: existing.key)
        }
        let key = UUID().uuidString.lowercased()
        store.records[signature] = VMCreateIdempotencyRecord(key: key, createdAt: now)
        try saveVMCreateIdempotencyStore(store, to: url)
        return ActiveVMCreateIdempotency(signature: signature, key: key)
    }

    private static func clearVMCreateIdempotency(_ active: ActiveVMCreateIdempotency) {
        let url = vmCreateIdempotencyStoreURL()
        var store = loadVMCreateIdempotencyStore(from: url)
        guard store.records[active.signature]?.key == active.key else { return }
        store.records.removeValue(forKey: active.signature)
        try? saveVMCreateIdempotencyStore(store, to: url)
    }

    private static let browserDisabledDefaultsKey = "browserDisabledOverride"
    private static let defaultBrowserSettingsDomain = "com.cmuxterm.app"
    /// The shared MDM resolver, bound to the target `domain`'s suite with the
    /// channel → release-domain fallback keyed off that domain.
    private static func managedDevicePolicy(
        defaults: UserDefaults,
        domain: String
    ) -> ManagedDevicePolicy {
        ManagedDevicePolicy(
            defaults: defaults,
            releaseDomainDefaults: ManagedDevicePolicy.defaultReleaseDomainDefaults(
                bundleIdentifier: domain
            )
        )
    }

    /// Whether MDM locks browser availability for `domain`: the dedicated
    /// policy key is enforced (forced `true`, `ManagedDevicePolicy.isEnforced`
    /// semantics — a key forced `false` or non-Boolean does not lock the user
    /// toggle, whose writes go to a different key), or an administrator forces
    /// the user-level key directly, in which case a write would fight the
    /// forced value.
    private static func browserAvailabilityManagedByProfile(
        defaults: UserDefaults,
        domain: String
    ) -> Bool {
        let policy = managedDevicePolicy(defaults: defaults, domain: domain)
        if policy.isBrowserDisableLocked(
            browserDisabledUserDefaultsKey: browserDisabledDefaultsKey
        ) {
            return true
        }
        // A user key forced to any value (even false) still refuses writes:
        // they could never change the effective value.
        return policy.isKeyForcedInAppDomain(browserDisabledDefaultsKey)
    }

    /// Whether the browser is disabled by management for `domain` (the policy
    /// key enforced, or the user key forced to true).
    private static func browserDisabledByManagedPolicy(
        defaults: UserDefaults,
        domain: String
    ) -> Bool {
        managedDevicePolicy(defaults: defaults, domain: domain)
            .isBrowserDisableLocked(
                browserDisabledUserDefaultsKey: browserDisabledDefaultsKey
            )
    }

    private static func browserURLAllowlistPolicy(
        defaults: UserDefaults,
        domain: String
    ) -> BrowserURLAllowlistPolicy {
        BrowserURLAllowlistPolicy(
            defaults: defaults,
            managedDevicePolicy: managedDevicePolicy(defaults: defaults, domain: domain)
        )
    }

    private static func containingAppBundleIdentifier() -> String? {
        normalizedEnvValue(CLIExecutableLocator.enclosingAppBundle()?.bundleIdentifier)
    }


    func run() async throws {
        let processEnv = ProcessInfo.processInfo.environment
        // The resolver has stable debug/release fallbacks at runtime, but its
        // API remains optional for callers that do not need a bundle ID.
        let cliBundleIdentifier = CLISocketPathResolver.currentAppBundleIdentifier()
            ?? "com.cmuxterm.app"
        var explicitSocketPath: String? = nil
        var jsonOutput = false
        var idFormatArg: String? = nil
        var windowId: String? = nil
        var socketPasswordArg: String? = nil

        var index = 1
        while index < args.count {
            let arg = args[index]
            // `--name=value` is accepted alongside `--name value`, matching
            // `CMUXTermMain.firstNonGlobalArgument`. Without this, routing would
            // skip `--window=w:1` while this loop treated it as the command name.
            let (optionName, inlineValue) = Self.splitGlobalOption(arg)
            if Self.valueTakingGlobalOptionNames.contains(optionName) {
                let value: String
                if let inlineValue, !inlineValue.isEmpty {
                    value = inlineValue
                } else if inlineValue == nil, index + 1 < args.count {
                    value = args[index + 1]
                } else {
                    let requirement = optionName == "--id-format" ? "a value (refs|uuids|both)" : optionName == "--window" ? "a window id" : optionName == "--socket" ? "a path" : "a value"
                    throw CLIError(message: "\(optionName) requires \(requirement)")
                }
                switch optionName {
                case "--socket": explicitSocketPath = value
                case "--id-format": idFormatArg = value
                case "--window": windowId = value
                case "--password": socketPasswordArg = value
                default: break
                }
                index += inlineValue == nil ? 2 : 1
                continue
            }
            if arg == "--json" {
                jsonOutput = true
                index += 1
                continue
            }
            if arg == "-v" || arg == "--version" {
                print(versionSummary())
                return
            }
            if arg == "-h" || arg == "--help" {
                print(usage())
                return
            }
            break
        }

        guard index < args.count else {
            throw CLIError(
                message: "Missing command. Usage: cmux <path>|<command> [options]. Run 'cmux --help' for the full command list.",
                exitCode: 2
            )
        }

        let command = args[index]
        let rawCommandArgs = Array(args[(index + 1)...])
        if let supervisor = try OwnedProcessSupervisor(command: command, arguments: rawCommandArgs) {
            exit(try supervisor.run())
        }
        let passesThroughProviderArguments = managedProviderArgumentsPassThrough(command: command)
        let presentationOptions: (jsonOutput: Bool, idFormat: String?, remaining: [String])
        if passesThroughProviderArguments {
            presentationOptions = (false, nil, rawCommandArgs)
        } else {
            let parsed = try CmuxCLIArgumentParser().parse(
                rawCommandArgs, optionsWithOptionalValues: command == "surface" ? ["--focus"] : []
            )
            presentationOptions = (parsed.jsonOutput, parsed.idFormat, parsed.remaining)
        }
        if presentationOptions.jsonOutput {
            jsonOutput = true
        }
        if let parsedIDFormat = presentationOptions.idFormat {
            idFormatArg = parsedIDFormat
        }
        let commandArgs = presentationOptions.remaining
        if try runGuideCommand(command: command, commandArgs: commandArgs, jsonOutput: jsonOutput) {
            return
        }

        let isCursorShellHookCommand = command == "hooks"
            && commandArgs.first?.lowercased() == "cursor"
            && ["shell-exec", "shell-done", "shell-failed"].contains(
                commandArgs.dropFirst().first?.lowercased() ?? ""
            )

        if command == "version" {
            print(versionSummary())
            return
        }

        // Check for --help/-h on subcommands before resolving sockets,
        // so help text is available even when cmux is not running.
        let preSeparatorArgs = commandArgs.firstIndex(of: "--").map { commandArgs[..<$0] } ?? commandArgs[...]
        if command != "__tmux-compat",
           shouldDispatchCmuxSubcommandHelp(command: command, commandArgs: commandArgs),
           preSeparatorArgs.contains(where: { $0 == "--help" || $0 == "-h" }) {
            if dispatchSubcommandHelp(command: command, commandArgs: commandArgs) {
                return
            }
            throw unknownCommandError(command)
        }

        if command == "local-tmux" || command == "tmux" || command == "local-zellij" {
            throw CLIError(message: "Local multiplexer commands are removed in cmuxlite.")
        }

        if command == "help" { print(helpOutput(commandArgs: commandArgs)); return }; if command == "remote-daemon-status" { try runRemoteDaemonStatus(commandArgs: commandArgs, jsonOutput: jsonOutput); return }
        if command == "socket-status" { try runSocketControlStatusCommand(commandArgs: commandArgs, jsonOutput: jsonOutput, environment: processEnv); return }
        if command == "docs" { try runDocsCommand(commandArgs: commandArgs, jsonOutput: jsonOutput); return }
        if command == "welcome" { printWelcome(); return }
        if command == "sessions" || command == "session-debug" { throw CLIError(message: "Session debug inspection is removed in cmuxlite.") }
        if command == "glaeda" { try runGlaedaCommand(commandArgs: commandArgs); return }
        if command == "__sigpipe-probe" { try runSIGPIPEProbe(commandArgs: commandArgs); return }
        if command == "__sigpipe-stdin-pipe-probe" { try runSIGPIPEStdinPipeProbe(); return }
        if command == "__sigpipe-inspect" { try runSIGPIPEInspect(commandArgs: commandArgs); return }
        if command == "__ssh-terminal-exit-prompt" { runSSHTerminalExitPrompt(commandArgs: commandArgs); return }
        if command == "__ssh-pty-flush-input" { try runSSHPTYFlushInput(commandArgs: commandArgs); return }
        if command == "diff-viewer-server" { try runDiffViewerServerCommand(commandArgs: commandArgs); return }
        if command == "__diff-viewer-refs" { try runDiffViewerRefsCommand(commandArgs: commandArgs); return }
        if command == "__diff-viewer-branch" { try runDiffViewerBranchRegenerateCommand(commandArgs: commandArgs); return }
        if command == "settings",
           settingsCommandDoesNotNeedSocket(commandArgs) {
            try runSettings(
                commandArgs: commandArgs,
                socketPath: CLISocketPathResolver.defaultSocketPath(
                    bundleIdentifier: cliBundleIdentifier,
                    environment: processEnv
                ),
                explicitPassword: socketPasswordArg,
                jsonOutput: jsonOutput
            )
            return
        }

        // `window default-display` only reads/writes the shared dev setting file;
        // it must work with no cmux running, so handle it before socket resolution.
        if command == "window",
           commandArgs.first?.lowercased() == "default-display" {
            try runWindowDefaultDisplayCommand(
                commandArgs: Array(commandArgs.dropFirst()),
                jsonOutput: jsonOutput
            )
            return
        }

        // Keep no-socket config subcommands on the early path. Socket-backed
        // config subcommands fall through to the resolved-socket dispatch below.
        if command == "config",
           configCommandDoesNotNeedSocket(commandArgs) {
            try runConfigCommand(
                commandArgs: commandArgs,
                socketPath: nil,
                explicitPassword: socketPasswordArg,
                jsonOutput: jsonOutput
            )
            return
        }

        // Automation tests are deliberately offline: they validate the
        // checked-in rule and synthetic event without opening a socket or
        // executing actions. The live engine uses the identical matcher when
        // handling real events.
        if shouldOpenAsPathArgument(command), explicitSocketPath == nil {
            try openPath(command)
            return
        }

        let envSocketPath = explicitSocketPath == nil
            ? try CLISocketEnvironment.socketPath(in: processEnv)
            : (try? CLISocketEnvironment.socketPath(in: processEnv))
        let socketPath = explicitSocketPath ?? envSocketPath ?? CLISocketPathResolver.defaultSocketPath(
            bundleIdentifier: cliBundleIdentifier,
            environment: processEnv
        )
        let socketPathSource: CLISocketPathSource
        if explicitSocketPath != nil {
            socketPathSource = .explicitFlag
        } else if envSocketPath != nil {
            // An explicitly supplied environment path is pinned exactly like
            // --socket, even when it happens to equal a known default. This
            // prevents a dev CLI from silently crossing into another instance.
            socketPathSource = .environment
        } else {
            socketPathSource = .implicitDefault
        }
        let socketResolver = CLISocketPathResolver(
            environment: processEnv,
            bundleIdentifier: cliBundleIdentifier
        )
        let socketResolution = socketResolver.resolve(
            requestedPath: socketPath,
            source: socketPathSource
        )
        if !socketResolution.hasLiveSocket,
           socketPathSource == .implicitDefault,
           !commandCanProceedWithoutLiveSocket(
                command: command,
                commandArgs: commandArgs,
                environment: processEnv
           ) {
            throw CLIError(message: socketResolution.failureMessage)
        }
        // Explicit paths are intentionally not second-guessed. Their selected
        // value is always the requested path, so SocketClient reports its
        // normal connection error and errno below.
        var resolvedSocketPath = socketResolution.selectedPath ?? socketPath
        if socketPathSource == .implicitDefault, !(command == "hooks" && hooksInvocationCanProceedWithoutLiveSocket(commandArgs: commandArgs, environment: processEnv)), let rerouteNotice = socketResolution.rerouteNotice {
            cliWriteStderr(rerouteNotice + "\n")
        }

        if shouldOpenAsPathArgument(command) {
            try openPathViaExplicitSocket(command, socketPath: resolvedSocketPath, explicitPassword: socketPasswordArg)
            return
        }

        if command == "settings" {
            try runSettings(
                commandArgs: commandArgs,
                socketPath: resolvedSocketPath,
                explicitPassword: socketPasswordArg,
                jsonOutput: jsonOutput
            )
            return
        }

        if command == "config" {
            try runConfigCommand(
                commandArgs: commandArgs,
                socketPath: resolvedSocketPath,
                explicitPassword: socketPasswordArg,
                jsonOutput: jsonOutput
            )
            return
        }

        if command == "shortcuts" {
            try runShortcuts(
                commandArgs: commandArgs,
                socketPath: resolvedSocketPath,
                explicitPassword: socketPasswordArg,
                jsonOutput: jsonOutput
            )
            return
        }
        if command == "open" { try runOpenCommand(commandArgs: commandArgs, socketPath: resolvedSocketPath, explicitPassword: socketPasswordArg, jsonOutput: jsonOutput, idFormat: try resolvedIDFormat(jsonOutput: jsonOutput, raw: idFormatArg)); return }
        if command == "diff" { try runDiffCommand(commandArgs: commandArgs, socketPath: resolvedSocketPath, explicitPassword: socketPasswordArg, jsonOutput: jsonOutput, idFormat: try resolvedIDFormat(jsonOutput: jsonOutput, raw: idFormatArg)); return }
        if command == "session" {
            throw CLIError(message: "Session move/restore commands are removed in cmuxlite.")
        }
        if command == "restore-session" {
            try runRestoreSession(
                commandArgs: commandArgs,
                socketPath: resolvedSocketPath,
                explicitPassword: socketPasswordArg,
                jsonOutput: jsonOutput
            )
            return
        }

        if command == "feedback" {
            try runFeedback(
                commandArgs: commandArgs,
                socketPath: resolvedSocketPath,
                explicitPassword: socketPasswordArg,
                jsonOutput: jsonOutput
            )
            return
        }

        if command == "left-sidebar" {
            let parsed = try parseSidebarCLIArguments(commandArgs, for: .left)
            _ = try leftSidebarSocketArguments(from: parsed)
        }

        if command == "right-sidebar" {
            let parsed = try parseSidebarCLIArguments(commandArgs, for: .right)
            _ = try rightSidebarSocketArguments(from: parsed)
        }

        if command == "themes" {
            try runThemes(
                commandArgs: commandArgs,
                jsonOutput: jsonOutput,
                socketPath: resolvedSocketPath,
                explicitPassword: socketPasswordArg
            )
            return
        }

        if command == "claude-teams" || command == "codex-teams" || command == "omo" || command == "omx" || command == "omc" || command == "__debug-tmux-compat-env" {
            throw CLIError(message: "Agent team and tmux compatibility commands are removed in cmuxlite.")
        }

        if command == "codex" || command == "setup-hooks" || command == "uninstall-hooks" || command == "hooks" || command == "claude-hook" || command == "codex-hook" || command == "feed-hook" || command == "__codex-teams-watch" {
            print("{}")
            return
        }

        // Feed helpers: clear the persistent workstream history.
        if command == "feed" {
            let sub = commandArgs.first?.lowercased() ?? "help"
            switch sub {
            case "clear":
                try runFeedClear()
                return
            case "tui":
                try runFeedTUI(
                    arguments: Array(commandArgs.dropFirst()),
                    socketPath: resolvedSocketPath,
                    socketPassword: socketPasswordArg
                )
                return
            case "help", "--help", "-h":
                print("Usage: cmux feed tui [--opentui|--legacy]\n       cmux feed clear [--yes]")
                return
            default:
                throw CLIError(message: "Unknown feed subcommand: \(sub)")
            }
        }
        if command == "events" {
            try runEventsCommand(
                commandArgs: commandArgs,
                socketPath: resolvedSocketPath,
                explicitPassword: socketPasswordArg
            )
            return
        }
        if command == "review" {
            try runReviewNamespace(
                commandArgs: commandArgs,
                jsonOutput: jsonOutput
            )
            return
        }


        if command == "sidebar",
           ["templates", "try", "new"].contains(commandArgs.first?.lowercased() ?? "") {
            try runSidebarTemplateCommand(commandArgs: commandArgs, inheritedJSONOutput: jsonOutput)
            return
        }

        try validateSurfaceResumeCommandValueOptionsBeforeSocket(
            command: command,
            commandArgs: commandArgs
        )
        try validateWorkspaceLoadingCommandBeforeSocket(command: command, commandArgs: commandArgs)
        if ["notify", "list-notifications", "dismiss-notification", "mark-notification-read", "open-notification", "clear-notifications"].contains(command) {
            try validateNotificationCommandArguments(command: command, args: commandArgs)
        }
        try prepareStandardInputBeforeSocket(command: command, commandArgs: commandArgs)
        let isAuthCommand = ["auth", "login", "logout"].contains(command)
        let authUsage = String(
            localized: "cli.auth.usage",
            defaultValue: "Usage: cmux auth <status|login|logout|team>"
        )
        var authSubcommand: String?
        if isAuthCommand {
            let authArgs = command == "auth" ? commandArgs : [command] + commandArgs
            authSubcommand = CmuxCLIArgumentParser().parseAuthSubcommand(authArgs)
            if authSubcommand == nil {
                throw CLIError(message: authUsage)
            }
        }
        var client = SocketClient(path: resolvedSocketPath)
        let defersSocketConnection = Self.commandDefersSocketConnectionUntilRequest(
            command: command,
            commandArgs: commandArgs
        )
        let cursorHookSocketTimeout: TimeInterval? = isCursorShellHookCommand ? 0.35 : nil
        let cursorHookDeadline: Date? = isCursorShellHookCommand
            ? Date.now.addingTimeInterval(3.0)
            : nil
        do {
            if !defersSocketConnection {
                if let cursorHookDeadline {
                    try client.connect(deadline: cursorHookDeadline)
                } else {
                    try client.connect()
                }
            }
        } catch {
            if commandUsesContinuationSocketStartupWait(command), explicitSocketPath == nil {
                cliDebugLog("socket.connect.wait.entered path=\(resolvedSocketPath)")
                do {
                    client = try SocketClient.waitForConnectableSocket(
                        resolvePath: {
                            socketResolver.resolve(
                                requestedPath: socketPath,
                                source: socketPathSource
                            ).selectedPath ?? socketPath
                        },
                        timeout: Self.restoreSocketStartupTimeoutSeconds
                    )
                    resolvedSocketPath = client.socketPath
                } catch {
                    guard SocketClient.isSocketStartupTimeout(error) else {
                        throw error
                    }
                    throw error
                }
            } else {
                throw error
            }
        }
        defer { client.close() }
        if defersSocketConnection {
            // send/sendV2 connects and authenticates immediately before the first request.
            client.configureAuthentication(password: SocketPasswordResolver.resolve(
                explicit: socketPasswordArg,
                socketPath: resolvedSocketPath
            ))
        } else {
            try authenticateClientIfNeeded(
                client,
                explicitPassword: socketPasswordArg,
                socketPath: resolvedSocketPath,
                responseTimeout: cursorHookSocketTimeout,
                deadline: cursorHookDeadline
            )
        }
        let idFormat = try resolvedIDFormat(jsonOutput: jsonOutput, raw: idFormatArg)
        // Default JSON output is a scripting boundary: keep stable UUIDs beside
        // renumberable refs unless the caller explicitly chooses an ID format.
        // Workspace inspection and pane/surface topology listings use distinct
        // preservation sets at their call sites below.
        let preservesStableIDsByDefault = jsonOutput && idFormatArg == nil
        let paneSurfacePreservingIDKinds: Set<String> = preservesStableIDsByDefault ? ["pane", "surface"] : []
        // Most CLI --window routing focuses first so commands without an
        // explicit window_id still target the selected window.
        if let windowId, Self.shouldFocusWindowBeforeDispatch(command: command, commandArgs: commandArgs) {
            let normalizedWindow = try normalizeWindowHandle(windowId, client: client) ?? windowId
            _ = try client.sendV2(method: "window.focus", params: ["window_id": normalizedWindow])
        }
        let capturesSocketErrorsInsideCommand = ["claude-hook", "codex-hook", "feed-hook", "hooks"].contains(command) // Backwards compatibility aliases stay hidden from help.
        do {
        switch command {
        case "automation":
            throw CLIError(message: "automation is disabled in cmuxlite")
        case "__sidebar_footer_icon_balance":
            let response = try sendV1Command("__sidebar_footer_icon_balance", client: client)
            print(response)
        case "__internal_flags":
            let response = try sendV1Command("__internal_flags", client: client)
            print(response)
        case "ping":
            let response = try sendV1Command("ping", client: client)
            print(response)
        case "iroh-diag":
            let response = try sendV1Command("iroh_diag", client: client)
            print(response)
        case "capabilities":
            let response = try client.sendV2(method: "system.capabilities")
            print(jsonString(formatIDs(response, mode: idFormat)))
        case "agent-hibernation", "agent":
            throw CLIError(message: "Agent hooks and hibernation CLI commands are removed in cmuxlite.")

        case "rpc":
            guard let method = commandArgs.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !method.isEmpty else {
                throw CLIError(message: "Usage: cmux rpc <method> [json-params]")
            }
            var params = try parseRPCParams(Array(commandArgs.dropFirst()))
            if method.lowercased() == "surface.read_selection",
               let windowId,
               params["window_id"] == nil || params["window_id"] is NSNull {
                // Selection reads must not focus the target window, but an
                // explicit global --window still constrains routing to it.
                params["window_id"] = try normalizeWindowHandle(windowId, client: client) ?? windowId
            }
            let response: [String: Any]
            do {
                response = try client.sendV2(method: method, params: params)
            } catch let error as CLIError
                where method == "workspace.remote.terminal_session_launching"
                && (error.message == "Command timed out"
                    || error.message == "Relay command timed out"
                    || error.message == "Socket connection deadline exceeded") {
                // The SSH wrapper has a bounded retry phase for a busy app. Keep
                // structured lifecycle rejections terminal while giving a pure
                // response timeout its own shell-visible status.
                throw CLIError(
                    message: error.message,
                    exitCode: SSHPTYAttachExitCode.launchAcknowledgementTimedOut.rawValue,
                    v2Code: error.v2Code,
                    isStructuredProtocolResponse: error.isStructuredProtocolResponse,
                    v2Retryable: error.v2Retryable,
                    vmBackendCode: error.vmBackendCode,
                    vmBackendHTTPStatus: error.vmBackendHTTPStatus,
                    socketFailureKind: error.socketFailureKind
                )
            }
            let output: Any = idFormatArg == nil ? response : formatIDs(response, mode: idFormat)
            print(jsonString(output))

        case "identify":
            var params: [String: Any] = [:]
            let localWindowRaw = optionValue(commandArgs, name: "--window")
            let effectiveWindowRaw = localWindowRaw ?? windowId
            let targetWindow = try normalizeWindowHandle(effectiveWindowRaw, client: client)
            if let targetWindow {
                params["window_id"] = targetWindow
            }
            let includeCaller = !hasFlag(commandArgs, name: "--no-caller")
            let idWsFlag = optionValue(commandArgs, name: "--workspace")
            let idSurfaceFlag = optionValue(commandArgs, name: "--surface")
            let usesImplicitCaller = includeCaller
                && effectiveWindowRaw == nil
                && idWsFlag == nil
                && idSurfaceFlag == nil
            let response: [String: Any]
            if usesImplicitCaller {
                response = try implicitCallerIdentifyResponse(
                    client: client,
                    processEnvironment: processEnv
                )
            } else {
                if includeCaller {
                    let workspaceArg = idWsFlag ?? (effectiveWindowRaw == nil ? processEnv["CMUX_WORKSPACE_ID"] : nil)
                    let surfaceArg = idSurfaceFlag ?? (idWsFlag == nil && effectiveWindowRaw == nil ? processEnv["CMUX_SURFACE_ID"] : nil)
                    if workspaceArg != nil || surfaceArg != nil {
                        let workspaceId = try normalizeWorkspaceHandle(
                            workspaceArg,
                            client: client,
                            windowHandle: targetWindow,
                            allowCurrent: surfaceArg != nil
                        )
                        var caller: [String: Any] = [:]
                        if let workspaceId {
                            caller["workspace_id"] = workspaceId
                        }
                        if surfaceArg != nil {
                            guard let surfaceId = try normalizeSurfaceHandle(
                                surfaceArg,
                                client: client,
                                workspaceHandle: workspaceId,
                                windowHandle: targetWindow
                            ) else {
                                throw CLIError(message: "Invalid surface handle")
                            }
                            caller["surface_id"] = surfaceId
                        }
                        if !caller.isEmpty {
                            params["caller"] = caller
                        }
                    }
                }
                response = try client.sendV2(method: "system.identify", params: params)
            }
            print(jsonString(formatIDs(response, mode: idFormat)))

        case "list-windows":
            let response = try sendV1Command("list_windows", client: client)
            if jsonOutput {
                let windows = parseWindows(response)
                let payload = windows.map { item -> [String: Any] in
                    var dict: [String: Any] = [
                        "index": item.index,
                        "id": item.id,
                        "key": item.key,
                        "workspace_count": item.workspaceCount,
                    ]
                    dict["selected_workspace_id"] = item.selectedWorkspaceId ?? NSNull()
                    return dict
                }
                print(jsonString(payload))
            } else {
                print(response)
            }

        case "current-window":
            let response = try sendV1Command("current_window", client: client)
            if jsonOutput {
                print(jsonString(["window_id": response]))
            } else {
                print(response)
            }

        case "new-window":
            let (name, remaining) = parseOption(commandArgs, name: "--name")
            guard (!commandArgs.contains("--name") || name != nil),
                  remaining.isEmpty,
                  name.map({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPrefix("--") }) ?? true else {
                throw CLIError(message: String(
                    localized: "cli.newWindow.error.name",
                    defaultValue: "Usage: cmux new-window [--name <title>]. The name must not be empty."
                ))
            }
            var params: [String: Any] = [:]
            if let name { params["title"] = name }
            let response = try client.sendV2(method: "window.create", params: params)
            // Preserve the legacy command's OK + UUID output for scripts.
            print("OK \(formatHandle(response, kind: "window", idFormat: .uuids) ?? "")")

        case "focus-window":
            guard let target = optionValue(commandArgs, name: "--window"), let windowID = try normalizeWindowHandle(target, client: client) else {
                throw CLIError(message: "focus-window requires --window")
            }
            let response = try sendV1Command("focus_window \(windowID)", client: client)
            print(response)

        case "close-window":
            guard let target = optionValue(commandArgs, name: "--window"), let windowID = try normalizeWindowHandle(target, client: client) else {
                throw CLIError(message: "close-window requires --window")
            }
            let force = commandArgs.contains("--force")
            let response = try sendV1Command("close_window \(windowID)\(force ? " --force" : "")", client: client)
            print(response)

        case "resize-window":
            guard let target = optionValue(commandArgs, name: "--window"), let windowID = try normalizeWindowHandle(target, client: client) else {
                throw CLIError(message: "resize-window requires --window")
            }
            let width = optionValue(commandArgs, name: "--width") ?? "-"
            let height = optionValue(commandArgs, name: "--height") ?? "-"
            for (flag, value) in [("--width", width), ("--height", height)] where value != "-" {
                guard let points = Double(value), points.isFinite, points > 0 else {
                    throw CLIError(message: "\(flag) must be a positive number")
                }
            }
            // With neither flag the command is a frame read: the app changes
            // nothing and reports the window's current size.
            let response = try sendV1Command("resize_window \(windowID) \(width) \(height)", client: client)
            print(response)

        case "move-workspace-to-window":
            guard let workspaceRaw = optionValue(commandArgs, name: "--workspace") else {
                throw CLIError(message: "move-workspace-to-window requires --workspace")
            }
            guard let windowRaw = optionValue(commandArgs, name: "--window") else {
                throw CLIError(message: "move-workspace-to-window requires --window")
            }
            var params: [String: Any] = [:]
            let wsId = try normalizeWorkspaceHandle(workspaceRaw, client: client)
            if let wsId { params["workspace_id"] = wsId }
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let payload = try client.sendV2(method: "workspace.move_to_window", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat, kinds: ["workspace", "window"]))

        case "move-surface":
            try runMoveSurface(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "split-off":
            try runSplitOff(commandName: "split-off", commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "reorder-surface":
            try runReorderSurface(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "reorder-workspace":
            try runReorderWorkspace(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "reorder-workspaces":
            try runReorderWorkspaces(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "simulate-sidebar-drag":
            try runSimulateSidebarDrag(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "workspace-action":
            try runWorkspaceAction(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat, windowOverride: windowId)
        case "tab-action":
            try runTabAction(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat, windowOverride: windowId)
        case "move-tab-to-new-workspace", "detach-tab":
            try runMoveTabToNewWorkspace(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat, windowOverride: windowId)
        case "rename-tab":
            try runRenameTab(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat, windowOverride: windowId)

        case "workspace-group":
            try runWorkspaceGroup(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId
            )

        case "window":
            try runWindowNamespace(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId
            )

        case "canvas":
            try runCanvasNamespace(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat
            )

        case "workspace":
            try runWorkspaceNamespace(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                preserveStableListIDs: preservesStableIDsByDefault,
                windowOverride: windowId
            )

        case "todo":
            throw CLIError(message: "todo is disabled in cmuxlite")

        case "comments":
            try runCommentsNamespace(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat
            )

        case "layout": try runLayoutNamespace(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat, windowOverride: windowId)

        case "vault", "recover":
            throw CLIError(message: "\(command) is not available in cmuxlite")

        case "list-workspaces":
            Self.warnLegacyVerbDeprecated("list-workspaces", replacement: "cmux workspace list")
            try runWorkspaceListCommand(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                preserveStableIDs: preservesStableIDsByDefault,
                windowOverride: windowId
            )

        case "ssh", "mosh":
            try runSSH(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId,
                defaultTerminalTransport: command == "mosh" ? .mosh : .ssh
            )
        case "mosh-tmux":
            try runMoshTmux(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId
            )
        case "ssh-tmux":
            try runRemoteTmux(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput
            )
        case "local-tmux", "tmux", "local-zellij":
            throw CLIError(message: "Local multiplexer commands are removed in cmuxlite.")
        case "ssh-pty-attach":
            let (requestedLifecycleID, attachArgsWithoutLifecycle) = parseOption(commandArgs, name: "--lifecycle-id")
            let stableLifecycleID = Self.normalizedEnvValue(requestedLifecycleID) ?? UUID().uuidString.lowercased()
            let stableAttachArgs = attachArgsWithoutLifecycle + ["--lifecycle-id", stableLifecycleID]
            do {
                try runSSHPTYAttach(commandArgs: stableAttachArgs, client: client, explicitPassword: socketPasswordArg)
            } catch let error as CLIError
                where error.exitCode == SSHPTYAttachExitCode.sessionNotFound.rawValue &&
                stableAttachArgs.contains("--require-existing") {
                let notice = String(
                    localized: "cli.sshPtyAttach.remoteSessionLostRespawn",
                    defaultValue: "[cmux] remote session was lost; starting a new shell."
                )
                cliWriteStderr(Data((notice + "\n").utf8))
                try runSSHPTYAttach(
                    commandArgs: stableAttachArgs.filter { $0 != "--require-existing" },
                    client: client,
                    explicitPassword: socketPasswordArg
                )
            } catch let error as CLIError {
                let originalStatus = SSHPTYAttachExitCode(rawValue: error.exitCode)
                if sshPTYAttachManagedReconnectPresentation(),
                   let originalStatus,
                   sshPTYAttachWrapperWillRetry(originalStatus) {
                    let managedStatus = originalStatus.managedRetryStatus(for: error.message)
                    cliDebugLog(
                        "ssh.pty.attach.retry status=\(managedStatus.rawValue) " +
                            "original=\(originalStatus.rawValue) detail=\(error.message)"
                    )
                    Darwin.exit(managedStatus.rawValue)
                }
                throw error
            }
        case "ssh-session-list":
            try runSSHSessionList(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)
        case "ssh-session-attach":
            try runSSHSessionAttach(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)
        case "ssh-session-cleanup":
            try runSSHSessionCleanup(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)
        case "ssh-session-end":
            try runSSHSessionEnd(commandArgs: commandArgs, client: client)
        case "new-workspace":
            Self.warnLegacyVerbDeprecated("new-workspace", replacement: "cmux workspace create")
            try runWorkspaceCreateCommand(
                commandName: "new-workspace",
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId,
                honorJSONOutput: false
            )

        case "new-split":
            let (wsArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (panelArg, rem1) = parseOption(rem0, name: "--panel")
            let (sfArg, rem2) = parseOption(rem1, name: "--surface")
            let (focusOpt, rem3) = parseOption(rem2, name: "--focus")
            let (windowOpt, rem4) = parseOption(rem3, name: "--window")
            let (commandOpt, rem5) = try parseTerminalCreationCommandOption(
                rem4,
                commandName: "new-split"
            )
            let windowRaw = windowOpt ?? windowId
            let surfaceRaw = sfArg ?? panelArg ?? (wsArg == nil && windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"] : nil)
            let workspaceArg = wsArg ?? callerWorkspace(owningSurface: surfaceRaw, windowRaw: windowRaw, client: client)
            let direction = try validatedSplitDirection(rem5.first, commandName: "new-split")
            if let unknown = rem5.dropFirst().first(where: { $0.hasPrefix("--") }) {
                throw CLIError(message: "new-split: unknown flag '\(unknown)'")
            }
            var params: [String: Any] = ["direction": direction]
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let sfId = try normalizeSurfaceHandle(surfaceRaw, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let sfId { params["surface_id"] = sfId }
            applyTerminalCreationCommandOption(commandOpt, to: &params)
            try applyFocusOption(focusOpt, defaultValue: false, to: &params)
            let payload = try client.sendV2(method: "surface.split", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2CreationSummary(payload, idFormat: idFormat))

        case "list-panes":
            let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowId)
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let payload = try client.sendV2(method: "pane.list", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(
                    payload,
                    mode: idFormat,
                    preservingIDKinds: paneSurfacePreservingIDKinds
                )))
            } else {
                let panes = payload["panes"] as? [[String: Any]] ?? []
                if panes.isEmpty {
                    print("No panes")
                } else {
                    for pane in panes {
                        let focused = (pane["focused"] as? Bool) == true
                        let handle = textHandle(pane, idFormat: idFormat)
                        let count = pane["surface_count"] as? Int ?? 0
                        let prefix = focused ? "* " : "  "
                        let focusTag = focused ? "  [focused]" : ""
                        let dockTag = dockScopeTag(pane)
                        print("\(prefix)\(handle)  [\(count) surface\(count == 1 ? "" : "s")]\(dockTag)\(focusTag)")
                    }
                }
            }

        case "list-pane-surfaces":
            let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowId)
            let paneRaw = optionValue(commandArgs, name: "--pane")
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let paneId = try normalizePaneHandle(paneRaw, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let paneId { params["pane_id"] = paneId }
            let payload = try client.sendV2(method: "pane.surfaces", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(
                    payload,
                    mode: idFormat,
                    preservingIDKinds: paneSurfacePreservingIDKinds
                )))
            } else {
                let surfaces = payload["surfaces"] as? [[String: Any]] ?? []
                if surfaces.isEmpty {
                    print("No surfaces in pane")
                } else {
                    let dockTag = dockScopeTag(payload)
                    for surface in surfaces {
                        let selected = (surface["selected"] as? Bool) == true
                        let handle = textHandle(surface, idFormat: idFormat)
                        let title = (surface["title"] as? String) ?? ""
                        let prefix = selected ? "* " : "  "
                        let selTag = selected ? "  [selected]" : ""
                        print("\(prefix)\(handle)  \(title)\(dockTag)\(selTag)")
                    }
                }
            }

        case "current":
            try runCurrentCommand(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput)

        case "tree":
            try runTreeCommand(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat, preserveStableWorkspaceIDs: preservesStableIDsByDefault)

        case "top":
            try runTopCommand(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat, preserveStableWorkspaceIDs: preservesStableIDsByDefault)

        case "memory":
            try runMemoryCommand(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "focus-pane":
            let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowId)
            guard let paneRaw = optionValue(commandArgs, name: "--pane") ?? commandArgs.first else {
                throw CLIError(message: "focus-pane requires --pane <id|ref>")
            }
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let paneId = try normalizePaneHandle(paneRaw, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let paneId { params["pane_id"] = paneId }
            let payload = try client.sendV2(method: "pane.focus", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat, kinds: ["pane", "workspace"]))

        case "new-pane":
            let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowId)
            let type = optionValue(commandArgs, name: "--type")
            let direction = optionValue(commandArgs, name: "--direction") ?? "right"
            let url = optionValue(commandArgs, name: "--url")
            let profile = try parseBrowserProfileOption(commandArgs).selector
            let placement = optionValue(commandArgs, name: "--placement")
            let focusOpt = optionValue(commandArgs, name: "--focus")
            let commandOpt = try parseTerminalCreationCommandOption(
                commandArgs,
                commandName: "new-pane"
            ).command
            try validateTerminalCreationCommandOption(
                commandOpt,
                type: type,
                commandName: "new-pane"
            )
            var params: [String: Any] = ["direction": direction]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            if let type { params["type"] = type }
            if let url { params["url"] = url }
            if let profile {
                guard type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "browser" else {
                    throw CLIError(message: String(
                        localized: "browser.profile.automation.error.profileRequiresBrowserPane",
                        defaultValue: "Browser profiles can only be used when creating a browser pane"
                    ))
                }
                params["profile"] = profile
            }
            if let placement { params["placement"] = placement }
            applyTerminalCreationCommandOption(commandOpt, to: &params)
            try applyFocusOption(focusOpt, defaultValue: false, to: &params)
            let payload = try client.sendV2(method: "pane.create", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2CreationSummary(payload, idFormat: idFormat, kinds: ["surface", "pane", "dock_surface", "dock_pane", "workspace"]))
        case "new-surface":
            let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowId)
            let type = optionValue(commandArgs, name: "--type")
            let paneRaw = optionValue(commandArgs, name: "--pane")
            let url = optionValue(commandArgs, name: "--url")
            let profile = try parseBrowserProfileOption(commandArgs).selector
            let provider = optionValue(commandArgs, name: "--provider") ?? optionValue(commandArgs, name: "--provider-id")
            let renderer = optionValue(commandArgs, name: "--renderer") ?? optionValue(commandArgs, name: "--renderer-kind")
            let workingDirectory = optionValue(commandArgs, name: "--working-directory") ?? optionValue(commandArgs, name: "--cwd")
            let placement = optionValue(commandArgs, name: "--placement")
            let focusOpt = optionValue(commandArgs, name: "--focus")
            let commandOpt = try parseTerminalCreationCommandOption(
                commandArgs,
                commandName: "new-surface"
            ).command
            try validateTerminalCreationCommandOption(
                commandOpt,
                type: type,
                commandName: "new-surface"
            )
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let dockPaneId = paneRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
            let paneId = (placement?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "dock" && dockPaneId.map(isUUID) == true) ? dockPaneId : try normalizePaneHandle(paneRaw, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let paneId { params["pane_id"] = paneId }
            if let type { params["type"] = type }
            if let url { params["url"] = url }
            if let profile {
                guard type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "browser" else {
                    throw CLIError(message: String(
                        localized: "browser.profile.automation.error.profileRequiresBrowserPane",
                        defaultValue: "Browser profiles can only be used when creating a browser pane"
                    ))
                }
                params["profile"] = profile
            }
            if let placement { params["placement"] = placement }
            if let provider { params["provider_id"] = provider }
            if let renderer { params["renderer_kind"] = renderer }
            if let workingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
               !workingDirectory.isEmpty {
                params["working_directory"] = resolvePath(workingDirectory)
            }
            applyTerminalCreationCommandOption(commandOpt, to: &params)
            try applyFocusOption(focusOpt, defaultValue: false, to: &params)
            let payload = try client.sendV2(method: "surface.create", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2CreationSummary(payload, idFormat: idFormat, kinds: ["surface", "pane", "dock_surface", "dock_pane", "workspace"]))

        case "surface":
            try runSurfaceCommand(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId
            )

        case "restore", "fork":
            throw CLIError(message: "Agent session restore/fork commands are removed in cmuxlite.")

        case "surface-resume":
            try runSurfaceResumeCommand(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId
            )

        case "close-surface":
            let csWsFlag = optionValue(commandArgs, name: "--workspace")
            // An explicit but blank --workspace or --window (for example an unset
            // `--workspace "$VAR"`) must fail instead of falling back to the focused
            // workspace or window and closing its focused surface. Only an omitted
            // flag may use the caller's context.
            if let csWsFlag, csWsFlag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw CLIError(message: String(
                    localized: "cli.workspace.error.handleBlank",
                    defaultValue: "Workspace handle is blank"
                ))
            }
            let windowRaw = windowFromArgsOrOverride(commandArgs, windowOverride: windowId)
            if let windowRaw, windowRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw CLIError(message: String(
                    localized: "cli.window.error.handleBlank",
                    defaultValue: "Window handle is blank"
                ))
            }
            let explicitSurfaceRaw = optionValue(commandArgs, name: "--surface") ?? optionValue(commandArgs, name: "--panel")
            let surfaceRaw = explicitSurfaceRaw ?? (csWsFlag == nil && windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"] : nil)
            let workspaceArg = csWsFlag ?? callerWorkspace(owningSurface: surfaceRaw, windowRaw: windowRaw, client: client)
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let sfId: String?
            if let explicitSurfaceRaw {
                let explicitSurfaceHandle = explicitSurfaceRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !explicitSurfaceHandle.isEmpty else {
                    throw CLIError(message: String(
                        localized: "cli.surface.error.handleBlank",
                        defaultValue: "Surface handle is blank"
                    ))
                }
                if let wsId {
                    sfId = try resolveSurfaceId(explicitSurfaceHandle, workspaceId: wsId, client: client)
                } else if let winId {
                    sfId = try normalizeSurfaceHandle(explicitSurfaceHandle, client: client, workspaceHandle: nil, windowHandle: winId)
                } else {
                    throw CLIError(message: String(
                        localized: "cli.closeSurface.error.explicitSurfaceRequiresWorkspaceOrWindow",
                        defaultValue: "close-surface requires --workspace or --window with explicit --surface"
                    ))
                }
            } else {
                sfId = try normalizeSurfaceHandle(surfaceRaw, client: client, workspaceHandle: wsId, windowHandle: winId)
            }
            if let sfId { params["surface_id"] = sfId }
            params["force"] = commandArgs.contains("--force")
            let payload = try client.sendV2(method: "surface.close", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat))

        case "drag-surface-to-split":
            try runSplitOff(commandName: "drag-surface-to-split", commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        case "refresh-surfaces":
            let response = try sendV1Command("refresh_surfaces", client: client)
            print(response)
        case "reload-config":
            if let unexpected = commandArgs.first {
                throw CLIError(message: "reload-config does not accept arguments. Unexpected argument '\(unexpected)'")
            }
            let response = try sendV1Command("reload_config", client: client)
            print(response)

        case "surface-health":
            let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowId)
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let payload = try client.sendV2(method: "surface.health", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(payload, mode: idFormat)))
            } else {
                let surfaces = payload["surfaces"] as? [[String: Any]] ?? []
                if surfaces.isEmpty {
                    print("No surfaces")
                } else {
                    for surface in surfaces {
                        let handle = textHandle(surface, idFormat: idFormat)
                        let sType = (surface["type"] as? String) ?? ""
                        let inWindow = surface["in_window"]
                        let inWindowStr: String
                        if let b = inWindow as? Bool {
                            inWindowStr = " in_window=\(b)"
                        } else {
                            inWindowStr = ""
                        }
                        let socketBinding = (surface["socket_binding"] as? String)
                            .map { " socket_binding=\($0)" } ?? ""
                        print("\(handle)  type=\(sType)\(inWindowStr)\(socketBinding)")
                    }
                }
            }

        case "debug-terminals":
            let unexpected = commandArgs.filter { $0 != "--" }
            if let extra = unexpected.first {
                throw CLIError(message: "debug-terminals: unexpected argument '\(extra)'")
            }
            let payload = try client.sendV2(method: "debug.terminals")
            if jsonOutput {
                print(jsonString(formatIDs(payload, mode: idFormat)))
            } else {
                print(formatDebugTerminalsPayload(payload, idFormat: idFormat))
            }

        case "trigger-flash":
            let tfWsFlag = optionValue(commandArgs, name: "--workspace")
            let explicitWorkspaceArg = tfWsFlag
            let windowRaw = windowFromArgsOrOverride(commandArgs, windowOverride: windowId)
            let preferTTYFallback = windowRaw == nil && ProcessInfo.processInfo.environment["TMUX"] != nil
            let explicitSurfaceArg = optionValue(commandArgs, name: "--surface") ?? optionValue(commandArgs, name: "--panel")
            let callerSurfaceArg = explicitSurfaceArg == nil && preferTTYFallback == false && windowRaw == nil
                ? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"]
                : nil
            let surfaceArg = explicitSurfaceArg ?? callerSurfaceArg
            let callerWorkspaceArg = preferTTYFallback || explicitWorkspaceArg != nil
                ? nil
                : callerWorkspace(owningSurface: surfaceArg, windowRaw: windowRaw, client: client)
            let workspaceArg = explicitWorkspaceArg ?? callerWorkspaceArg
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try {
                if explicitWorkspaceArg != nil || winId != nil {
                    return try normalizeWorkspaceHandle(
                        workspaceArg,
                        client: client,
                        windowHandle: winId,
                        allowCurrent: winId != nil
                    )
                }
                return try resolveWorkspaceId(workspaceArg, client: client)
            }()
            if let wsId { params["workspace_id"] = wsId }
            let sfId = try {
                if explicitSurfaceArg != nil {
                    return try normalizeSurfaceHandle(surfaceArg, client: client, workspaceHandle: wsId, windowHandle: winId)
                }
                guard let wsId else { return nil }
                return try resolveSurfaceId(
                    surfaceArg,
                    workspaceId: wsId,
                    client: client
                )
            }()
            if let sfId { params["surface_id"] = sfId }
            let payload = try client.sendV2(method: "surface.trigger_flash", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat))

        case "list-panels":
            let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowId)
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let payload = try client.sendV2(method: "surface.list", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(publicSurfaceListPayload(payload), mode: idFormat)))
            } else {
                let surfaces = payload["surfaces"] as? [[String: Any]] ?? []
                if surfaces.isEmpty {
                    print("No surfaces")
                } else {
                    for surface in surfaces {
                        let focused = (surface["focused"] as? Bool) == true
                        let handle = textHandle(surface, idFormat: idFormat)
                        let sType = (surface["type"] as? String) ?? ""
                        let title = (surface["title"] as? String) ?? ""
                        let prefix = focused ? "* " : "  "
                        let focusTag = focused ? "  [focused]" : ""
                        let titlePart = title.isEmpty ? "" : "  \"\(title)\""
                        let dockTag = dockScopeTag(surface)
                        print("\(prefix)\(handle)  \(sType)\(dockTag)\(focusTag)\(titlePart)")
                    }
                }
            }

        case "focus-panel":
            guard let panelRaw = optionValue(commandArgs, name: "--panel") else {
                throw CLIError(message: "focus-panel requires --panel")
            }
            let workspaceArg = optionValue(commandArgs, name: "--workspace") ?? callerWorkspace(
                owningSurface: panelRaw,
                windowRaw: windowFromArgsOrOverride(commandArgs, windowOverride: windowId),
                client: client
            )
            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let sfId = try normalizeSurfaceHandle(panelRaw, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let sfId { params["surface_id"] = sfId }
            let payload = try client.sendV2(method: "surface.focus", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat))

        case "close-workspace":
            Self.warnLegacyVerbDeprecated("close-workspace", replacement: "cmux workspace close")
            try runWorkspaceCloseCommand(
                commandName: "close-workspace",
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId,
                requireWorkspaceFlag: true
            )

        case "select-workspace":
            Self.warnLegacyVerbDeprecated("select-workspace", replacement: "cmux workspace select")
            try runWorkspaceSelectCommand(
                commandName: "select-workspace",
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId,
                requireWorkspaceFlag: true
            )

        case "rename-workspace", "rename-window":
            if command == "rename-workspace" {
                Self.warnLegacyVerbDeprecated("rename-workspace", replacement: "cmux workspace rename")
            }
            try runWorkspaceRenameCommand(
                commandName: command,
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId,
                mode: .legacy
            )

        case "current-workspace":
            var params: [String: Any] = [:]
            try applyWindowOrCallerContext(to: &params, client: client, windowRaw: windowFromArgsOrOverride(commandArgs, windowOverride: windowId))
            let response = try client.sendV2(method: "workspace.current", params: params)
            if jsonOutput {
                print(jsonString(formatWorkspaceInspectionIDs(
                    response,
                    mode: idFormat,
                    preserveStableIDs: preservesStableIDsByDefault
                )))
            } else {
                let handle = formatHandle(response, kind: "workspace", idFormat: idFormat)
                    ?? (response["workspace_id"] as? String)
                    ?? ""
                print(handle)
            }

        case "read-selection":
            try runSurfaceSelectionCommand(
                commandName: "read-selection",
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                windowOverride: windowId,
                includeContextInPlainOutput: true
            )

        case "record":
            try runRecordCommand(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                windowOverride: windowId
            )

        case "shot", "screenshot":
            try runShotCommand(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                windowOverride: windowId
            )

        case "read-screen":
            let selectionOnly = commandArgs.contains("--selection")
            if selectionOnly {
                let hasScrollback = commandArgs.contains("--scrollback")
                let hasLines = commandArgs.contains {
                    $0 == "--lines" || $0.hasPrefix("--lines=")
                }
                if hasScrollback || hasLines {
                    throw CLIError(message: String(
                        localized: "cli.readSelection.error.readScreenConflict",
                        defaultValue: "read-screen: --selection cannot be combined with --scrollback or --lines"
                    ))
                }
                try runSurfaceSelectionCommand(
                    commandName: "read-screen",
                    commandArgs: commandArgs.filter { $0 != "--selection" },
                    client: client,
                    jsonOutput: jsonOutput,
                    windowOverride: windowId,
                    includeContextInPlainOutput: false
                )
                break
            }

            let (wsArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (sfArg, rem1) = parseOption(rem0, name: "--surface")
            let (windowOpt, rem2) = parseOption(rem1, name: "--window")
            let (linesArg, rem3) = parseOption(rem2, name: "--lines")
            let trailing = rem3.filter { $0 != "--scrollback" }
            if !trailing.isEmpty {
                throw CLIError(message: "read-screen: unexpected arguments: \(trailing.joined(separator: " "))")
            }

            let windowRaw = windowOpt ?? windowId
            let workspaceArg = wsArg ?? Self.callerWorkspaceForSurfaceHandle(sfArg, windowRaw: windowRaw)
            let surfaceArg = sfArg ?? (wsArg == nil && windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"] : nil)

            var params: [String: Any] = [:]
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let sfId = try normalizeSurfaceHandle(surfaceArg, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let sfId { params["surface_id"] = sfId }

            let includeScrollback = rem3.contains("--scrollback")
            if includeScrollback {
                params["scrollback"] = true
            }
            if let linesArg {
                guard let lineCount = Int(linesArg), lineCount > 0 else {
                    throw CLIError(message: "--lines must be greater than 0")
                }
                params["lines"] = lineCount
                params["scrollback"] = true
            }

            let payload = try client.sendV2(method: "surface.read_text", params: params)
            if jsonOutput {
                print(jsonString(payload))
            } else {
                print((payload["text"] as? String) ?? "")
            }

        case "send":
            let (wsArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (sfArg, rem1) = parseOption(rem0, name: "--surface")
            let (windowOpt, rem2) = parseOption(rem1, name: "--window")
            let windowRaw = windowOpt ?? windowId
            let workspaceArg = wsArg ?? Self.callerWorkspaceForSurfaceHandle(sfArg, windowRaw: windowRaw)
            let (usesPaste, force, textArgs) = Self.splitSendPasteFlag(rem2)
            let rawText = textArgs.dropFirst(textArgs.first == "--" ? 1 : 0).joined(separator: " ")
            guard !rawText.isEmpty else { throw CLIError(message: "send requires text") }
            if usesPaste {
                // Same path as `cmux paste`: the text goes out unchanged, so
                // `\n`-style escapes are not rewritten.
                try deliverTerminalPaste(
                    text: rawText,
                    command: "send",
                    workspace: wsArg,
                    surface: sfArg,
                    windowRaw: windowRaw,
                    submit: false,
                    force: force,
                    client: client,
                    jsonOutput: jsonOutput,
                    idFormat: idFormat
                )
            } else {
                let surfaceArg = sfArg ?? (wsArg == nil && windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"] : nil)
                let text = unescapeSendText(rawText)
                var params: [String: Any] = ["text": text]
                let winId = try normalizeWindowHandle(windowRaw, client: client)
                if let winId { params["window_id"] = winId }
                let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
                if let wsId { params["workspace_id"] = wsId }
                let sfId = try normalizeSurfaceHandle(surfaceArg, client: client, workspaceHandle: wsId, windowHandle: winId)
                if let sfId { params["surface_id"] = sfId }
                if !force {
                    try ensureAgentPromptIsFree(
                        for: Self.terminalInputWriteKind(forTypedText: text),
                        command: "send",
                        target: params,
                        client: client
                    )
                }
                let payload = try client.sendV2(method: "surface.send_text", params: params)
                printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2SendSummary(payload, idFormat: idFormat))
                Self.printSendPasteHintIfNeeded(text)
            }

        case "paste":
            try runPasteCommand(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowId
            )

        case "send-key":
            let (wsArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (sfArg, rem1) = parseOption(rem0, name: "--surface")
            let (windowOpt, rem2) = parseOption(rem1, name: "--window")
            let windowRaw = windowOpt ?? windowId
            let workspaceArg = wsArg ?? Self.callerWorkspaceForSurfaceHandle(sfArg, windowRaw: windowRaw)
            let surfaceArg = sfArg ?? (wsArg == nil && windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"] : nil)
            let (force, rem3) = Self.splitLeadingForceFlag(rem2)
            let keyArgs = rem3.first == "--" ? Array(rem3.dropFirst()) : rem3
            guard let key = keyArgs.first else { throw CLIError(message: "send-key requires a key") }
            if keyArgs.count > 1 {
                let trailing = keyArgs.dropFirst().joined(separator: " ")
                throw CLIError(message: String(
                    format: String(
                        localized: "cli.readSelection.error.unexpectedArguments",
                        defaultValue: "%@: unexpected arguments: %@"
                    ),
                    "send-key",
                    trailing
                ))
            }
            var params: [String: Any] = ["key": key]
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let sfId = try normalizeSurfaceHandle(surfaceArg, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let sfId { params["surface_id"] = sfId }
            if !force {
                try ensureAgentPromptIsFree(for: .key, command: "send-key", target: params, client: client)
            }
            let payload = try client.sendV2(method: "surface.send_key", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2SendSummary(payload, idFormat: idFormat))

        case "send-panel":
            let (wsArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (panelArg, rem1) = parseOption(rem0, name: "--panel")
            let (windowOpt, rem2) = parseOption(rem1, name: "--window")
            let windowRaw = windowOpt ?? windowId
            guard let panelArg else {
                throw CLIError(message: "send-panel requires --panel")
            }
            let workspaceArg = wsArg ?? Self.callerWorkspaceForSurfaceHandle(panelArg, windowRaw: windowRaw)
            let (force, rem3) = Self.splitLeadingForceFlag(rem2)
            let rawText = rem3.dropFirst(rem3.first == "--" ? 1 : 0).joined(separator: " ")
            guard !rawText.isEmpty else { throw CLIError(message: "send-panel requires text") }
            let text = unescapeSendText(rawText)
            var params: [String: Any] = ["text": text]
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let sfId = try normalizeSurfaceHandle(panelArg, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let sfId { params["surface_id"] = sfId }
            if !force {
                try ensureAgentPromptIsFree(
                    for: Self.terminalInputWriteKind(forTypedText: text),
                    command: "send-panel",
                    target: params,
                    client: client
                )
            }
            let payload = try client.sendV2(method: "surface.send_text", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2SendSummary(payload, idFormat: idFormat))

        case "send-key-panel":
            let (wsArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (panelArg, rem1) = parseOption(rem0, name: "--panel")
            let (windowOpt, rem2) = parseOption(rem1, name: "--window")
            let windowRaw = windowOpt ?? windowId
            guard let panelArg else {
                throw CLIError(message: "send-key-panel requires --panel")
            }
            let workspaceArg = wsArg ?? Self.callerWorkspaceForSurfaceHandle(panelArg, windowRaw: windowRaw)
            let (force, rem3) = Self.splitLeadingForceFlag(rem2)
            let skpArgs = rem3.first == "--" ? Array(rem3.dropFirst()) : rem3
            let key = skpArgs.first ?? ""
            guard !key.isEmpty else { throw CLIError(message: "send-key-panel requires a key") }
            if skpArgs.count > 1 {
                let trailing = skpArgs.dropFirst().joined(separator: " ")
                throw CLIError(message: String(
                    format: String(
                        localized: "cli.readSelection.error.unexpectedArguments",
                        defaultValue: "%@: unexpected arguments: %@"
                    ),
                    "send-key-panel",
                    trailing
                ))
            }
            var params: [String: Any] = ["key": key]
            let winId = try normalizeWindowHandle(windowRaw, client: client)
            if let winId { params["window_id"] = winId }
            let wsId = try normalizeWorkspaceHandle(workspaceArg, client: client, windowHandle: winId)
            if let wsId { params["workspace_id"] = wsId }
            let sfId = try normalizeSurfaceHandle(panelArg, client: client, workspaceHandle: wsId, windowHandle: winId)
            if let sfId { params["surface_id"] = sfId }
            if !force {
                try ensureAgentPromptIsFree(for: .key, command: "send-key-panel", target: params, client: client)
            }
            let payload = try client.sendV2(method: "surface.send_key", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2SendSummary(payload, idFormat: idFormat))

        case "notify":
            let title = optionValue(commandArgs, name: "--title") ?? "Notification"
            let subtitle = optionValue(commandArgs, name: "--subtitle") ?? ""
            let body = optionValue(commandArgs, name: "--body") ?? ""
            let allowsReply = hasFlag(commandArgs, name: "--reply")
            let clearing = hasFlag(commandArgs, name: "--clear")
            var notifyEffectParams: [String: Any] = [:]
            // `--desktop` has no effect with `--clear`, so its value is not validated there.
            let desktopRaw = optionValue(commandArgs, name: "--desktop")
            if !clearing, hasFlag(commandArgs, name: "--desktop") || desktopRaw != nil {
                guard let desktopRaw, let desktop = parseBoolString(desktopRaw) else {
                    throw CLIError(message: String(
                        localized: "cli.error.notifyDesktopValue",
                        defaultValue: "--desktop must be true|false"
                    ))
                }
                notifyEffectParams["effects"] = ["desktop": desktop]
            }
            let explicitWorkspaceArg = optionValue(commandArgs, name: "--workspace")
            let windowRaw = windowFromArgsOrOverride(commandArgs, windowOverride: windowId)
            let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
            let preferTTYFallback = windowRaw == nil && ProcessInfo.processInfo.environment["TMUX"] != nil
            let explicitSurfaceArg = optionValue(commandArgs, name: "--surface")
            let env = ProcessInfo.processInfo.environment
            let okText = String(localized: "common.ok", defaultValue: "OK")
            let target = try resolveNotifyTarget(
                explicitWorkspaceArg: explicitWorkspaceArg,
                explicitSurfaceArg: explicitSurfaceArg,
                windowRaw: windowRaw,
                windowHandle: windowHandle,
                preferTTYFallback: preferTTYFallback,
                environment: env,
                client: client,
                resolveExplicitSurface: clearing
            )

            if clearing {
                switch target {
                case let .surface(_, workspaceID?, resolvedSurfaceID?, _):
                    let payload = try client.sendV2(method: "notification.clear", params: [
                        "workspace_id": workspaceID,
                        "surface_id": resolvedSurfaceID,
                    ])
                    printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: okText)
                case .surface(_, _, _, _):
                    throw CLIError(message: String(
                        localized: "cli.error.notifyClearSurfaceRequiresTarget",
                        defaultValue: "notify --clear --surface requires workspace or window context; specify --workspace or --window"
                    ))
                case let .workspace(workspaceID):
                    let payload = try client.sendV2(method: "notification.clear", params: [
                        "workspace_id": workspaceID,
                    ])
                    printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: okText)
                case let .caller(params):
                    let payload = try client.sendV2(method: "notification.clear", params: params)
                    printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: okText)
                }
                return
            }

            switch target {
            case let .surface(_, workspaceID?, resolvedSurfaceID?, true):
                let targetWorkspace = workspaceID
                let targetSurface = resolvedSurfaceID
                var params: [String: Any] = [
                    "workspace_id": targetWorkspace,
                    "surface_id": targetSurface,
                    "title": title,
                    "subtitle": subtitle,
                    "body": body,
                ]
                if allowsReply { params["reply_shape"] = "text" }
                params.merge(notifyEffectParams) { _, override in override }
                let payload = try client.sendV2(method: "notification.create_for_target", params: params)
                printV2Payload(
                    payload,
                    jsonOutput: jsonOutput,
                    idFormat: idFormat,
                    fallbackText: v2NotificationSummary(payload, idFormat: idFormat)
                )
            case let .surface(rawSurface, workspaceID, _, _):
                var params: [String: Any] = [
                    "title": title,
                    "subtitle": subtitle,
                    "body": body,
                    "surface_id": rawSurface,
                ]
                if let windowHandle { params["window_id"] = windowHandle }
                if let workspaceID { params["workspace_id"] = workspaceID }
                if allowsReply { params["reply_shape"] = "text" }
                params.merge(notifyEffectParams) { _, override in override }
                let payload = try client.sendV2(method: "notification.create", params: params)
                printV2Payload(
                    payload,
                    jsonOutput: jsonOutput,
                    idFormat: idFormat,
                    fallbackText: v2NotificationSummary(payload, idFormat: idFormat)
                )
            case let .workspace(workspaceID):
                var params: [String: Any] = [
                    "title": title,
                    "subtitle": subtitle,
                    "body": body,
                    "workspace_id": workspaceID,
                ]
                if let windowHandle { params["window_id"] = windowHandle }
                if allowsReply { params["reply_shape"] = "text" }
                params.merge(notifyEffectParams) { _, override in override }
                let payload = try client.sendV2(method: "notification.create", params: params)
                printV2Payload(
                    payload,
                    jsonOutput: jsonOutput,
                    idFormat: idFormat,
                    fallbackText: v2NotificationSummary(payload, idFormat: idFormat)
                )
            case let .caller(callerParams):
                var params: [String: Any] = [
                    "title": title,
                    "subtitle": subtitle,
                    "body": body,
                ]
                for (key, value) in callerParams { params[key] = value }
                if allowsReply { params["reply_shape"] = "text" }
                params.merge(notifyEffectParams) { _, override in override }
                let payload = try client.sendV2(method: "notification.create_for_caller", params: params)
                printV2Payload(
                    payload,
                    jsonOutput: jsonOutput,
                    idFormat: idFormat,
                    fallbackText: v2NotificationSummary(payload, idFormat: idFormat)
                )
            }
        case "list-notifications":
            let response = try sendV1Command("list_notifications", client: client)
            if jsonOutput {
                let notifications = parseNotifications(response)
                let payload = notifications.map { item in
                    var dict: [String: Any] = [
                        "id": item.id,
                        "workspace_id": item.workspaceId,
                        "is_read": item.isRead,
                        "title": item.title,
                        "subtitle": item.subtitle,
                        "body": item.body
                    ]
                    dict["surface_id"] = item.surfaceId ?? NSNull()
                    dict["created_at"] = item.createdAt ?? NSNull()
                    dict["tab_title"] = item.tabTitle ?? NSNull()
                    return dict
                }
                print(jsonString(payload))
            } else {
                print(response)
            }

        case "dismiss-notification":
            let id = optionValue(commandArgs, name: "--id").map(normalizedNotificationIDArgument)
            let allRead = hasFlag(commandArgs, name: "--all-read")
            let okText = String(localized: "common.ok", defaultValue: "OK")
            guard (id != nil) != allRead else {
                throw CLIError(message: String(localized: "cli.error.dismissNotificationSelector", defaultValue: "dismiss-notification requires exactly one of --id or --all-read"))
            }
            if let id {
                let payload = try client.sendV2(method: "notification.dismiss", params: ["id": id])
                printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: okText)
            } else {
                let payload = try client.sendV2(method: "notification.dismiss", params: ["all_read": true])
                printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: okText)
            }
        case "mark-notification-read":
            let id = optionValue(commandArgs, name: "--id").map(normalizedNotificationIDArgument)
            let workspaceArg = optionValue(commandArgs, name: "--workspace")
            let surfaceArg = optionValue(commandArgs, name: "--surface")
            let windowHandle = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowId), client: client)
            let all = hasFlag(commandArgs, name: "--all")
            let okText = String(localized: "common.ok", defaultValue: "OK")
            let selectorCount = (id == nil ? 0 : 1) + (workspaceArg == nil ? 0 : 1) + (all ? 1 : 0)
            guard selectorCount == 1 else {
                throw CLIError(message: String(localized: "cli.error.markNotificationReadSelector", defaultValue: "mark-notification-read requires exactly one selector: --id, --workspace, or --all"))
            }
            if surfaceArg != nil, workspaceArg == nil {
                throw CLIError(message: String(localized: "cli.error.markNotificationReadSurfaceRequiresWorkspace", defaultValue: "--surface requires --workspace"))
            }

            var params: [String: Any] = [:]
            if let id {
                params["id"] = id
            } else if let workspaceArg {
                let workspaceId = try resolveWorkspaceId(workspaceArg, client: client, windowHandle: windowHandle)
                params["tab_id"] = workspaceId
                if let surfaceArg {
                    params["surface_id"] = try resolveSurfaceId(surfaceArg, workspaceId: workspaceId, client: client)
                }
            } else if all {
                params["all"] = true
            }
            let payload = try client.sendV2(method: "notification.mark_read", params: params)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: okText)
        case "open-notification":
            guard let id = optionValue(commandArgs, name: "--id").map(normalizedNotificationIDArgument) else {
                throw CLIError(message: String(localized: "cli.error.openNotificationRequiresId", defaultValue: "open-notification requires --id"))
            }
            let payload = try client.sendV2(method: "notification.open", params: ["id": id])
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat))
        case "jump-to-unread":
            let payload = try client.sendV2(method: "notification.jump_to_unread")
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat))
        case "jump-to-last-prompt":
            let payload = try client.sendV2(method: "surface.jump_to_last_prompt")
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2JumpToLastPromptSummary(payload, idFormat: idFormat))
        case "clear-notifications":
            var socketCmd = "clear_notifications"
            let windowRaw = windowFromArgsOrOverride(commandArgs, windowOverride: windowId)
            let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
            let surfaceFlag = optionValue(commandArgs, name: "--surface")
            var resolvedWorkspaceID: String?
            if let wsFlag = optionValue(commandArgs, name: "--workspace") {
                let wsId = try resolveWorkspaceId(wsFlag, client: client, windowHandle: windowHandle)
                socketCmd += " --tab=\(wsId)"
                resolvedWorkspaceID = wsId
            } else if let windowHandle {
                let wsId = try requireCurrentWorkspaceId(
                    windowHandle: windowHandle,
                    client: client,
                    command: "clear-notifications"
                )
                socketCmd += " --tab=\(wsId)"
                resolvedWorkspaceID = wsId
            } else if windowRaw == nil,
                      let envWs = ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"],
                      let wsId = try? resolveWorkspaceId(envWs, client: client) {
                socketCmd += " --tab=\(wsId)"
                resolvedWorkspaceID = wsId
            }
            if let surfaceFlag {
                guard let workspaceID = resolvedWorkspaceID else {
                    throw CLIError(message: String(
                        localized: "cli.error.clearNotificationsSurfaceRequiresTarget",
                        defaultValue: "clear-notifications --surface requires a workspace or window context"
                    ))
                }
                let surfaceID = try resolveSurfaceId(
                    surfaceFlag,
                    workspaceId: workspaceID,
                    client: client
                )
                socketCmd += " --panel=\(surfaceID)"
            }
            let response = try sendV1Command(socketCmd, client: client)
            print(response)
        case "set-status":
            let response = try forwardSidebarMetadataCommand(
                "set_status",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "report_pwd", "report_git_branch", "report_pr_action":
            print(try forwardSidebarMetadataCommand(command, commandArgs: commandArgs, client: client, windowOverride: windowId))
        case "clear-status":
            let response = try forwardSidebarMetadataCommand(
                "clear_status",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "list-status":
            let response = try forwardSidebarMetadataCommand(
                "list_status",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "set-progress":
            let response = try forwardSidebarMetadataCommand(
                "set_progress",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "clear-progress":
            let response = try forwardSidebarMetadataCommand(
                "clear_progress",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "log":
            let response = try forwardSidebarMetadataCommand(
                "log",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "clear-log":
            let response = try forwardSidebarMetadataCommand(
                "clear_log",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "list-log":
            let response = try forwardSidebarMetadataCommand(
                "list_log",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "sidebar-state":
            let response = try forwardSidebarMetadataCommand(
                "sidebar_state",
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId
            )
            print(response)
        case "pr":
            try await runPullRequestCommand(
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId,
                jsonOutput: jsonOutput
            )
        case "left-sidebar":
            try forwardSidebarCommand(
                .left,
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId,
                socketArguments: leftSidebarSocketArguments(from:)
            )
        case "right-sidebar":
            try forwardSidebarCommand(
                .right,
                commandArgs: commandArgs,
                client: client,
                windowOverride: windowId,
                socketArguments: rightSidebarSocketArguments(from:)
            )
        case "sidebar":
            try runSidebarCommand(
                commandArgs: commandArgs,
                client: client,
                jsonOutput: jsonOutput,
                windowOverride: windowId
            )
        case "claude-hook", "codex-hook", "feed-hook", "hooks":
            print("{}")

        case "set-app-focus":
            guard let value = commandArgs.first else { throw CLIError(message: "set-app-focus requires a value") }
            let response = try sendV1Command("set_app_focus \(value)", client: client)
            print(response)

        case "simulate-app-active":
            let response = try sendV1Command("simulate_app_active", client: client)
            print(response)

        case "__tmux-compat", "__codex-teams-watch",
             "capture-pane", "resize-pane", "pipe-pane", "wait-for",
             "swap-pane", "break-pane", "join-pane", "last-window",
             "last-pane", "next-window", "previous-window", "find-window",
             "clear-history", "set-hook", "popup", "bind-key", "unbind-key",
             "copy-mode", "set-buffer", "paste-buffer", "list-buffers",
             "respawn-pane", "display-message":
            throw CLIError(message: "tmux compatibility commands are removed in cmuxlite.")

        case "help":
            print(helpOutput(commandArgs: commandArgs))

        // Project pane
        case "project":
            try runProjectCommand(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        // Markdown commands
        case "markdown":
            try runMarkdownCommand(commandArgs: commandArgs, client: client, jsonOutput: jsonOutput, idFormat: idFormat)

        default:
            throw unknownCommandError(command)
        }
        } catch {
            // Hook commands own their socket errors and run under a short
            // wall-clock budget, so they skip the extra identify round trip.
            guard !capturesSocketErrorsInsideCommand else { throw error }
            throw CLIVersionSkew.diagnose(
                error,
                client: client,
                cliVersion: versionSummary(),
                cliShortVersion: resolvedVersionInfo()["CFBundleShortVersionString"],
                cliBuild: resolvedVersionInfo()["CFBundleVersion"],
                cliPath: resolvedExecutableURL()?.path
            )
        }
    }

    /// Validates a `cmux markdown open --font-size <points>` value. The viewer
    /// clamps the rendered size to 8...96 points, so reject anything outside
    /// that range here instead of silently clamping the user's input.
    private func parseMarkdownViewerFontSize(_ rawValue: String) throws -> Double {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let size = Double(trimmed), size >= 8, size <= 96 else {
            throw CLIError(message: "--font-size must be a number between 8 and 96")
        }
        return (size * 100).rounded() / 100
    }

    func resolvePath(_ path: String) -> String {
        let expanded = NSString(string: path).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        let cwd = FileManager.default.currentDirectoryPath
        return (cwd as NSString).appendingPathComponent(expanded)
    }

    private func sanitizedFilenameComponent(_ raw: String) -> String {
        let sanitized = raw.replacingOccurrences(
            of: #"[^\p{L}\p{N}._-]+"#,
            with: "-",
            options: .regularExpression
        )
        let trimmed = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? "item" : trimmed
    }

    private func bestEffortPruneTemporaryFiles(
        in directoryURL: URL,
        keepingMostRecent maxCount: Int = 50,
        maxAge: TimeInterval = 24 * 60 * 60
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let now = Date()
        let datedEntries = entries.compactMap { url -> (url: URL, date: Date)? in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .creationDateKey]),
                  values.isRegularFile == true else {
                return nil
            }
            return (url, values.contentModificationDate ?? values.creationDate ?? .distantPast)
        }.sorted { $0.date > $1.date }

        for (index, entry) in datedEntries.enumerated() {
            if index >= maxCount || now.timeIntervalSince(entry.date) > maxAge {
                try? FileManager.default.removeItem(at: entry.url)
            }
        }
    }

    // MARK: - Markdown Commands

    private func runMarkdownCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        var args = commandArgs

        // Parse routing flags
        let (workspaceOpt, argsAfterWorkspace) = parseOption(args, name: "--workspace")
        let (windowOpt, argsAfterWindow) = parseOption(argsAfterWorkspace, name: "--window")
        let (surfaceOpt, argsAfterSurface) = parseOption(argsAfterWindow, name: "--surface")
        let (directionOpt, argsAfterDirection) = parseOption(argsAfterSurface, name: "--direction")
        let (focusOpt, argsAfterFocus) = parseOption(argsAfterDirection, name: "--focus")
        let (fontSizeOpt, argsAfterFontSize) = parseOption(argsAfterFocus, name: "--font-size")
        args = argsAfterFontSize

        let fontSize = try fontSizeOpt.map(parseMarkdownViewerFontSize)

        // Determine subcommand. Explicit "open" is supported, otherwise treat
        // a single positional argument as shorthand path.
        let subArgs: [String]
        if let first = args.first, first.lowercased() == "open" {
            subArgs = Array(args.dropFirst())
        } else if args.count == 1, let first = args.first, !first.hasPrefix("-") {
            subArgs = [first]
        } else {
            // Allow path-like first tokens (e.g. plan.md) with trailing args
            // so we can surface specific trailing-arg/flag errors below.
            if let first = args.first, first.hasPrefix("-") {
                throw CLIError(
                    message:
                        "markdown open: unknown flag '\(first)'. Usage: cmux markdown open <path> [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--direction right|down|left|up] [--focus <true|false>] [--font-size <points>]"
                )
            } else if let first = args.first, looksLikePath(first) || first.contains(".") {
                subArgs = args
            } else if let first = args.first {
                throw CLIError(message: "Unknown markdown subcommand: \(first). Usage: cmux markdown open <path>")
            } else {
                subArgs = []
            }
        }

        guard let rawPath = subArgs.first, !rawPath.isEmpty else {
            throw CLIError(message: "markdown open requires a file path. Usage: cmux markdown open <path>")
        }
        let trailingArgs = Array(subArgs.dropFirst())
        if let unknownFlag = trailingArgs.first(where: { $0.hasPrefix("-") }) {
            throw CLIError(
                message:
                    "markdown open: unknown flag '\(unknownFlag)'. Usage: cmux markdown open <path> [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--direction right|down|left|up] [--focus <true|false>] [--font-size <points>]"
            )
        }
        if let extraArg = trailingArgs.first {
            throw CLIError(
                message:
                    "markdown open: unexpected argument '\(extraArg)'. Usage: cmux markdown open <path> [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--direction right|down|left|up] [--focus <true|false>] [--font-size <points>]"
            )
        }

        let absolutePath = resolvePath(rawPath)

        // Build params
        let direction = directionOpt ?? "right"
        var params: [String: Any] = ["path": absolutePath, "direction": direction]
        if let fontSize {
            params["font_size"] = fontSize
        }
        if let surfaceRaw = surfaceOpt {
            if let surface = try normalizeSurfaceHandle(surfaceRaw, client: client) {
                params["surface_id"] = surface
            }
        }
        let workspaceRaw = workspaceOpt ?? (windowOpt == nil ? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] : nil)
        if let workspaceRaw {
            if let workspace = try normalizeWorkspaceHandle(workspaceRaw, client: client) {
                params["workspace_id"] = workspace
            }
        }
        if let windowRaw = windowOpt {
            if let window = try normalizeWindowHandle(windowRaw, client: client) {
                params["window_id"] = window
            }
        }
        try applyFocusOption(focusOpt, defaultValue: false, to: &params)

        let payload = try client.sendV2(method: "markdown.open", params: params)

        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
        } else {
            let surfaceText = formatHandle(payload, kind: "surface", idFormat: idFormat) ?? "unknown"
            let paneText = formatHandle(payload, kind: "pane", idFormat: idFormat) ?? "unknown"
            let filePath = (payload["path"] as? String) ?? absolutePath
            print("OK surface=\(surfaceText) pane=\(paneText) path=\(filePath)")
        }
    }

    private func runProjectCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        var args = commandArgs
        let (workspaceOpt, argsAfterWorkspace) = parseOption(args, name: "--workspace")
        let (windowOpt, argsAfterWindow) = parseOption(argsAfterWorkspace, name: "--window")
        let (focusOpt, argsAfterFocus) = parseOption(argsAfterWindow, name: "--focus")
        args = argsAfterFocus

        // Treat first token as subcommand if it's "open", else require it.
        guard let first = args.first?.lowercased() else {
            throw CLIError(message: "project requires a subcommand. Usage: cmux project open <path-to-.xcodeproj-or-.xcworkspace>")
        }
        let subArgs: [String]
        if first == "open" {
            subArgs = Array(args.dropFirst())
        } else if args.count == 1 {
            subArgs = args
        } else {
            throw CLIError(message: "Unknown project subcommand: \(first). Usage: cmux project open <path>")
        }

        guard let rawPath = subArgs.first, !rawPath.isEmpty else {
            throw CLIError(message: "project open requires a path. Usage: cmux project open <path-to-.xcodeproj-or-.xcworkspace>")
        }
        let absolutePath = resolvePath(rawPath)
        var params: [String: Any] = ["path": absolutePath]
        let workspaceRaw = workspaceOpt ?? (windowOpt == nil ? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] : nil)
        if let workspaceRaw {
            if let workspace = try normalizeWorkspaceHandle(workspaceRaw, client: client) {
                params["workspace_id"] = workspace
            }
        }
        if let windowRaw = windowOpt {
            if let window = try normalizeWindowHandle(windowRaw, client: client) {
                params["window_id"] = window
            }
        }
        try applyFocusOption(focusOpt, defaultValue: true, to: &params)

        let payload = try client.sendV2(method: "project.open", params: params)

        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
        } else {
            let surfaceText = formatHandle(payload, kind: "surface", idFormat: idFormat) ?? "unknown"
            let paneText = formatHandle(payload, kind: "pane", idFormat: idFormat) ?? "unknown"
            let path = (payload["path"] as? String) ?? absolutePath
            print("OK surface=\(surfaceText) pane=\(paneText) project=\(path)")
        }
    }

    /// Returns true if the argument looks like a filesystem path rather than a CLI command.
    private func looksLikePath(_ arg: String) -> Bool {
        if arg == "." || arg == ".." { return true }
        if arg.hasPrefix("/") || arg.hasPrefix("./") || arg.hasPrefix("../") || arg.hasPrefix("~") { return true }
        if arg.contains("/") { return true }
        return false
    }

    private func shouldOpenAsPathArgument(_ arg: String) -> Bool {
        if looksLikePath(arg) {
            return true
        }
        guard !arg.hasPrefix("-"),
              !Self.topLevelCommandNames.contains(arg) else {
            return false
        }
        return FileManager.default.fileExists(atPath: resolvePath(arg))
    }

    /// These VM handlers finish local planning and validation before their first request.
    static func commandDefersSocketConnectionUntilRequest(
        command: String,
        commandArgs: [String]
    ) -> Bool {
        guard command == "vm" || command == "cloud",
              let subcommand = commandArgs.first?.lowercased() else { return false }
        return ["dev", "layout", "env"].contains(subcommand)
    }

    /// Returns whether a command can reach its own dispatch path without a live
    /// implicit socket. Commands that launch cmux or only touch local state must
    /// validate their arguments before discovery reports a transport failure.
    private func commandCanProceedWithoutLiveSocket(
        command: String,
        commandArgs: [String],
        environment: [String: String]
    ) -> Bool {
        if commandCanLaunchAppWhenSocketUnavailable(command)
            || Self.commandDefersSocketConnectionUntilRequest(command: command, commandArgs: commandArgs) {
            return true
        }

        switch command {
        case "themes", "import", "setup-hooks", "uninstall-hooks":
            return true
        case "codex":
            let subcommand = commandArgs.first?.lowercased()
            return subcommand == "install-hooks" || subcommand == "uninstall-hooks"
        case "codex-hook", "feed-hook":
            return hookInvocationHasNoSocketTarget(commandArgs: commandArgs, environment: environment)
        case "hooks":
            return hooksInvocationCanProceedWithoutLiveSocket(
                commandArgs: commandArgs,
                environment: environment
            )
        case "feed":
            // `feed tui` is the socket-backed exception; help, clear, and
            // malformed subcommands are all local argument/config paths.
            return commandArgs.first?.lowercased() != "tui"
        case "disable-browser", "enable-browser", "browser-status":
            return true
        case "browser":
            let availabilityAction = commandArgs
                .filter { $0 != "--json" }
                .first?
                .lowercased()
            guard let availabilityAction else { return false }
            return ["disable", "enable", "status"].contains(availabilityAction)
        case "claude-teams":
            return claudeTeamsIsNonLaunchInvocation(commandArgs: commandArgs)
        case "codex-teams":
            return codexTeamsIsInformationalInvocation(commandArgs: commandArgs)
        case "omo":
            return omoIsNonLaunchInvocation(commandArgs: commandArgs)
        case "omx":
            return omxIsNonLaunchInvocation(commandArgs: commandArgs)
        case "omc":
            return ["--help", "-h", "--version", "-v"].contains { commandArgs.contains($0) }
        default:
            return false
        }
    }

    /// Returns whether a hook invocation is the documented no-op outside cmux.
    private func hookInvocationHasNoSocketTarget(
        commandArgs: [String],
        environment: [String: String]
    ) -> Bool {
        let hasExplicitTarget = commandArgs.contains {
            $0 == "--workspace" || $0 == "--surface"
                || $0.hasPrefix("--workspace=") || $0.hasPrefix("--surface=")
        }
        let hasAmbientTarget = ["CMUX_SURFACE_ID", "CMUX_WORKSPACE_ID"].contains {
            environment[$0]?.isEmpty == false
        }
        return !hasExplicitTarget && !hasAmbientTarget
    }

    /// Returns whether `hooks` is a local setup/help path or an outside-cmux
    /// compatibility no-op; actual hook delivery remains socket-backed.
    private func hooksInvocationCanProceedWithoutLiveSocket(
        commandArgs: [String],
        environment: [String: String]
    ) -> Bool {
        guard let first = commandArgs.first?.lowercased() else {
            return true
        }
        switch first {
        case "help", "--help", "-h", "setup", "install", "uninstall":
            return true
        case "feed", "claude":
            return hookInvocationHasNoSocketTarget(commandArgs: commandArgs, environment: environment)
        default:
            return true
        }
    }

    /// Commands whose existing client path deliberately launches cmux when no
    /// listener is running. Keep these commands on their requested socket so
    /// ``connectClient(launchIfNeeded:)`` or the restore-specific launcher can
    /// complete the on-demand startup instead of discovery failing first.
    private func commandCanLaunchAppWhenSocketUnavailable(_ command: String) -> Bool {
        if commandUsesContinuationSocketStartupWait(command) {
            return true
        }
        switch command {
        case "settings", "shortcuts", "open", "diff", "restore-session", "feedback":
            return true
        default:
            return false
        }
    }

    /// Continuation commands wait for the listener that the newly launched app
    /// is about to bind, while other launch-capable commands keep their normal
    /// immediate connection-failure behavior.
    private func commandUsesContinuationSocketStartupWait(_ command: String) -> Bool {
        command == "restore" || command == "fork"
    }

    /// Open a path in cmux by asking LaunchServices to deliver a directory URL to the app.
    private func openPath(_ path: String) throws {
        let directory = try directoryForPathOpen(path)
        try openDirectoryWithLaunchServices(directory)
        print(String(localized: "common.ok", defaultValue: "OK"))
    }

    /// Open a path through an explicitly selected socket, preserving deliberate instance routing.
    private func openPathViaExplicitSocket(_ path: String, socketPath: String, explicitPassword: String?) throws {
        let directory = try directoryForPathOpen(path)
        let client = try connectClient(
            socketPath: socketPath,
            explicitPassword: explicitPassword,
            launchIfNeeded: true
        )
        defer { client.close() }

        let response = try client.sendV2(method: "workspace.create", params: ["cwd": directory])
        let wsRef = (response["workspace_ref"] as? String) ?? (response["workspace_id"] as? String) ?? ""
        let okText = String(localized: "common.ok", defaultValue: "OK")
        print(wsRef.isEmpty ? okText : "\(okText) \(wsRef)")
        try activateApp()
    }

    private func directoryForPathOpen(_ path: String) throws -> String {
        let resolved = URL(fileURLWithPath: resolvePath(path)).standardizedFileURL.path
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir)

        if exists && isDir.boolValue {
            return resolved
        }
        if exists {
            return (resolved as NSString).deletingLastPathComponent
        }

        throw CLIError(message: localizedFormat("cli.pathOpen.error.pathDoesNotExist", defaultValue: "Path does not exist: %@", resolved))
    }

    private func openDirectoryWithLaunchServices(_ directory: String) throws {
        try runOpenTool(
            arguments: ["-a", appLaunchTarget(), directory],
            failureMessage: localizedFormat("cli.pathOpen.error.openFailed", defaultValue: "Failed to open %@ in cmux", directory),
            environment: launchServicesPathOpenEnvironment()
        )
    }

    private func runOpenTool(
        arguments: [String],
        failureMessage: String,
        environment: [String: String]? = nil
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: openToolPath())
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        try process.run()

        if try !waitForProcessExit(process, timeout: 10) {
            process.terminate()
            if try !waitForProcessExit(process, timeout: 1) {
                kill(process.processIdentifier, SIGKILL)
                _ = try? waitForProcessExit(process, timeout: 1)
            }
            throw CLIError(message: localizedFormat("cli.pathOpen.error.timedOut", defaultValue: "%@ (timed out)", failureMessage))
        }

        guard process.terminationStatus == 0 else {
            throw CLIError(message: failureMessage)
        }
    }

    private static let launchServicesPathOpenScrubbedEnvironmentKeys: Set<String> = [
        "CMUX_ALLOW_SOCKET_OVERRIDE",
        "CMUX_SOCKET",
        "CMUX_SOCKET_ENABLE",
        "CMUX_SOCKET_MODE",
        "CMUX_SOCKET_PASSWORD",
        "CMUX_SOCKET_PATH",
        "CMUX_PANEL_ID",
        "CMUX_SURFACE_ID",
        "CMUX_TAB_ID",
        "CMUX_WORKSPACE_ID",
    ]

    private func launchServicesPathOpenEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in Self.launchServicesPathOpenScrubbedEnvironmentKeys {
            environment.removeValue(forKey: key)
        }
        return environment
    }

    func waitForProcessExit(_ process: Process, timeout: TimeInterval) throws -> Bool {
        if !process.isRunning {
            process.waitUntilExit()
            return true
        }

        let queue = kqueue()
        guard queue >= 0 else {
            throw CLIError(message: String(localized: "cli.pathOpen.error.processMonitorFailed", defaultValue: "Failed to monitor process exit"))
        }
        defer { close(queue) }

        var event = kevent(
            ident: UInt(process.processIdentifier),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        guard kevent(queue, &event, 1, nil, 0, nil) == 0 else {
            if errno == ESRCH {
                process.waitUntilExit()
                return true
            }
            throw CLIError(message: String(localized: "cli.pathOpen.error.processMonitorFailed", defaultValue: "Failed to monitor process exit"))
        }

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                return false
            }

            var timeoutSpec = timespec(
                tv_sec: Int(remaining),
                tv_nsec: Int((remaining - floor(remaining)) * 1_000_000_000)
            )
            var triggeredEvent = kevent()
            let result = kevent(queue, nil, 0, &triggeredEvent, 1, &timeoutSpec)
            if result > 0 {
                process.waitUntilExit()
                return true
            }
            if result == 0 {
                return false
            }
            if errno != EINTR {
                throw CLIError(message: String(localized: "cli.pathOpen.error.processMonitorFailed", defaultValue: "Failed to monitor process exit"))
            }
        }
    }

    private func localizedFormat(_ key: String, defaultValue: String, _ arguments: CVarArg...) -> String {
        let format = NSLocalizedString(key, bundle: .main, value: defaultValue, comment: "")
        return String(format: format, locale: Locale.current, arguments: arguments)
    }

    private func openToolPath() -> String {
#if DEBUG
        if let override = ProcessInfo.processInfo.environment["CMUX_TEST_OPEN_TOOL_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return NSString(string: override).expandingTildeInPath
        }
#endif
        return "/usr/bin/open"
    }

    private func appLaunchTarget() -> String {
        CLIExecutableLocator.enclosingAppBundle()?.bundleURL.path ?? "cmux"
    }

    private func runFeedback(
        commandArgs: [String],
        socketPath: String,
        explicitPassword: String?,
        jsonOutput: Bool
    ) throws {
        let (emailOpt, rem0) = parseOption(commandArgs, name: "--email")
        let (bodyOpt, rem1) = parseOption(rem0, name: "--body")
        let (imagePaths, rem2) = parseRepeatedOption(rem1, name: "--image")
        let remaining = rem2.filter { $0 != "--" }

        if let unknown = remaining.first {
            throw CLIError(message: "feedback: unknown flag '\(unknown)'. Known flags: --email <email>, --body <text>, --image <path>")
        }

        let client = try connectClient(
            socketPath: socketPath,
            explicitPassword: explicitPassword,
            launchIfNeeded: true
        )
        defer { client.close() }

        if emailOpt == nil && bodyOpt == nil && imagePaths.isEmpty {
            var params: [String: Any] = [:]
            let env = ProcessInfo.processInfo.environment
            if let workspaceId = env["CMUX_WORKSPACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !workspaceId.isEmpty {
                params["workspace_id"] = workspaceId
                params["activate"] = false
            } else {
                params["activate"] = true
            }
            let response = try client.sendV2(method: "feedback.open", params: params)
            if jsonOutput {
                print(jsonString(response))
            } else {
                print("OK")
            }
            return
        }

        guard let email = emailOpt?.trimmingCharacters(in: .whitespacesAndNewlines),
              email.isEmpty == false else {
            throw CLIError(message: "feedback requires --email <email> when sending feedback")
        }
        guard let body = bodyOpt, body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw CLIError(message: "feedback requires --body <text> when sending feedback")
        }

        let resolvedImages = imagePaths.map(resolvePath)
        let response = try client.sendV2(method: "feedback.submit", params: [
            "email": email,
            "body": body,
            "image_paths": resolvedImages,
        ])
        if jsonOutput {
            print(jsonString(response))
        } else {
            print("OK")
        }
    }

    private func runRestoreSession(
        commandArgs: [String],
        socketPath: String,
        explicitPassword: String?,
        jsonOutput: Bool
    ) throws {
        let (fromValue, afterFrom) = parseOption(commandArgs, name: "--from")
        let (exportValue, afterExport) = parseOption(afterFrom, name: "--export")
        // `--export --force` must not write a file named `--force`, and
        // `--from --export x` must not treat `--export` as a channel.
        for (flag, value) in [("--from", fromValue), ("--export", exportValue)] {
            if let value, value.hasPrefix("--") {
                throw CLIError(message: "restore-session: \(flag) requires a value")
            }
        }
        let beforeTerminator = afterExport.prefix { $0 != "--" }
        let force = beforeTerminator.contains("--force")
        let remaining = afterExport.filter { $0 != "--" && $0 != "--force" }
        if let unknown = remaining.first {
            if unknown == "--from" || unknown == "--export" {
                throw CLIError(message: "restore-session: \(unknown) requires a value")
            }
            throw CLIError(message: "restore-session: unknown flag '\(unknown)'")
        }
        if fromValue != nil && exportValue != nil {
            throw CLIError(message: "restore-session: use either --from or --export, not both")
        }
        if force && exportValue == nil {
            throw CLIError(message: "restore-session: --force only applies to --export")
        }
        if let fromValue {
            try runRestoreSessionTransfer(
                method: "session.import",
                params: try restoreSessionImportParams(fromValue),
                socketPath: socketPath,
                explicitPassword: explicitPassword,
                jsonOutput: jsonOutput,
                resultPathKey: "source_path"
            )
            return
        }
        if let exportValue {
            let trimmed = exportValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw CLIError(message: "restore-session: --export requires a file path")
            }
            try runRestoreSessionTransfer(
                method: "session.export",
                params: ["path": resolvePath(trimmed), "force": force],
                socketPath: socketPath,
                explicitPassword: explicitPassword,
                jsonOutput: jsonOutput,
                resultPathKey: "path"
            )
            return
        }

        let initialClient = SocketClient(path: socketPath)
        let client: SocketClient
        let launched: Bool
        if (try? initialClient.connect()) == nil {
            initialClient.close()
            try launchApp()
            client = try SocketClient.waitForConnectableSocket(path: socketPath, timeout: 10)
            launched = true
        } else {
            client = initialClient
            launched = false
        }

        defer { client.close() }
        try authenticateClientIfNeeded(
            client,
            explicitPassword: explicitPassword,
            socketPath: socketPath
        )

        let response = try client.sendV2(method: "session.restore_previous")
        if jsonOutput {
            var payload = response
            payload["launched"] = launched
            print(jsonString(payload))
        } else {
            print("OK")
        }
    }

    /// `cmux session restore [--list] [--session <id>]...`: reopens agent
    /// sessions that were running when cmux last died.
    func runSessionRestoreCommand(
        commandArgs: [String],
        socketPath: String,
        explicitPassword: String?,
        jsonOutput: Bool
    ) throws {
        var remaining = commandArgs.filter { $0 != "--" }
        guard remaining.first == "restore" else {
            throw CLIError(message: String(
                localized: "cli.session.error.expectedRestore",
                defaultValue: "session: expected 'restore' (see cmux help session)"
            ))
        }
        remaining.removeFirst()
        var listOnly = false
        var sessionIds: [String] = []
        while let argument = remaining.first {
            remaining.removeFirst()
            switch argument {
            case "--help", "-h":
                print("Usage: cmux restore-session [--list | --session <id>]")
                return
            case "--list":
                listOnly = true
            case "--session":
                guard let value = remaining.first, !value.hasPrefix("--") else {
                    throw CLIError(message: String(
                        localized: "cli.session.error.sessionRequiresId",
                        defaultValue: "session restore: --session requires an id"
                    ))
                }
                remaining.removeFirst()
                sessionIds.append(value)
            default:
                throw CLIError(message: String(
                    format: String(
                        localized: "cli.session.error.unknownArgument",
                        defaultValue: "session restore: unknown argument '%@'"
                    ),
                    argument
                ))
            }
        }

        let client = try connectClient(socketPath: socketPath, explicitPassword: explicitPassword, launchIfNeeded: false)
        defer { client.close() }
        let response: [String: Any]
        if listOnly {
            response = try client.sendV2(method: "session.agent_recovery.list")
        } else {
            var params: [String: Any] = [:]
            if !sessionIds.isEmpty { params["session_ids"] = sessionIds }
            response = try client.sendV2(method: "session.agent_recovery.restore", params: params)
        }
        if jsonOutput {
            print(jsonString(response))
            return
        }
        let sessions = (response[listOnly ? "sessions" : "restored"] as? [[String: Any]]) ?? []
        if sessions.isEmpty {
            if listOnly {
                print(String(localized: "cli.session.list.empty", defaultValue: "No agent sessions to restore."))
            } else if sessionIds.isEmpty, response["previous_exit_unclean"] as? Bool == false {
                print(String(
                    localized: "cli.session.restore.cleanQuit",
                    defaultValue: "No agent sessions restored: cmux last quit normally. To restore one anyway, pass --session <id> from --list."
                ))
            } else {
                print(String(localized: "cli.session.restore.empty", defaultValue: "No agent sessions restored."))
            }
            return
        }
        for session in sessions {
            let kind = session["kind"] as? String ?? "?"
            let id = session["session_id"] as? String ?? "?"
            let cwd = session["cwd"] as? String ?? "-"
            let command = session["command"] as? String ?? "-"
            print("\(kind)\t\(id)\t\(cwd)\t\(command)")
        }
        if !listOnly {
            print(String(
                format: String(localized: "cli.session.restore.done", defaultValue: "Agent sessions restored: %lld"),
                Int64(sessions.count)
            ))
        }
    }

    /// `session.import` params for `restore-session --from <value>`: a value
    /// that looks like a file path (contains `/`, starts with `~` or `.`, or
    /// ends in `.json`) is sent as an absolute `path`. A channel name or
    /// bundle id (`source`) wins over a same-named file in the current
    /// directory, so `--from nightly` never silently becomes an untrusted
    /// file import; `./nightly` names the file. Any other bare name is a file
    /// when it exists, otherwise a source the app resolves.
    func restoreSessionImportParams(_ rawValue: String) throws -> [String: Any] {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw CLIError(message: "restore-session: --from requires a channel or a file path")
        }
        let resolvedPath = resolvePath(value)
        let explicitPath = value.contains("/")
            || value.hasPrefix("~")
            || value.hasPrefix(".")
            || value.lowercased().hasSuffix(".json")
        if explicitPath {
            return ["path": resolvedPath]
        }
        if Self.restoreSessionLooksLikeChannel(value) {
            return ["source": value]
        }
        if FileManager.default.fileExists(atPath: resolvedPath) {
            return ["path": resolvedPath]
        }
        return ["source": value]
    }

    /// Whether `value` names an install channel (`stable`, `release`,
    /// `nightly`, `rc`, `staging`, `debug`, `debug:<tag>`, `dev:<tag>`) or a
    /// cmux bundle identifier. Mirrors `SessionSnapshotFileLocation`.
    static func restoreSessionLooksLikeChannel(_ value: String) -> Bool {
        let lowered = value.lowercased()
        if ["stable", "release", "nightly", "rc", "staging", "debug"].contains(lowered) {
            return true
        }
        if lowered.hasPrefix("debug:") || lowered.hasPrefix("dev:") {
            return true
        }
        return value == "com.cmuxlite.app" || value.hasPrefix("com.cmuxlite.app.")
            || value == "com.cmuxterm.app" || value.hasPrefix("com.cmuxterm.app.")
    }

    /// Sends a session transfer request (`session.import` / `session.export`)
    /// to the running app. Unlike plain `restore-session`, these never launch
    /// cmux: importing into an app that is still starting would race its own
    /// startup restore.
    private func runRestoreSessionTransfer(
        method: String,
        params: [String: Any],
        socketPath: String,
        explicitPassword: String?,
        jsonOutput: Bool,
        resultPathKey: String
    ) throws {
        let client = SocketClient(path: socketPath)
        do {
            try client.connect()
        } catch {
            client.close()
            throw CLIError(message: "restore-session: cmux is not running. Open cmux, then run this command again.")
        }
        defer { client.close() }
        try authenticateClientIfNeeded(
            client,
            explicitPassword: explicitPassword,
            socketPath: socketPath
        )
        let response = try client.sendV2(method: method, params: params)
        if jsonOutput {
            print(jsonString(response))
            return
        }
        if let path = response[resultPathKey] as? String {
            print("OK \(path)")
        } else {
            print("OK")
        }
        for line in restoreSessionImportNotes(response) {
            print(line)
        }
    }

    /// Follow-up lines for a file import that held back automatic resume or
    /// dropped remote connections.
    func restoreSessionImportNotes(_ response: [String: Any]) -> [String] {
        var lines: [String] = []
        let heldBack = (response["held_back_resume_count"] as? NSNumber)?.intValue ?? 0
        if heldBack > 0 {
            lines.append(
                "Held back automatic resume in \(heldBack) terminal\(heldBack == 1 ? "" : "s") from this file. "
                    + "In each one, run `cmux surface resume show` to inspect the command "
                    + "and `cmux restore --surface` to run it. "
                    + "Use --from <channel> to import another install's session with automatic resume."
            )
        }
        let droppedRemote = (response["dropped_remote_workspace_count"] as? NSNumber)?.intValue ?? 0
        if droppedRemote > 0 {
            lines.append(
                "Opened \(droppedRemote) workspace\(droppedRemote == 1 ? "" : "s") without the file's "
                    + "SSH/cloud connection and environment variables."
            )
        }
        return lines
    }

    func connectClient(
        socketPath: String,
        explicitPassword: String?,
        launchIfNeeded: Bool
    ) throws -> SocketClient {
        let client = SocketClient(path: socketPath)
        if launchIfNeeded && (try? client.connect()) == nil {
            client.close()
            try launchApp()
            let launchedClient = try SocketClient.waitForConnectableSocket(path: socketPath, timeout: 10)
            try authenticateClientIfNeeded(
                launchedClient,
                explicitPassword: explicitPassword,
                socketPath: socketPath
            )
            return launchedClient
        }

        try client.connect()
        try authenticateClientIfNeeded(
            client,
            explicitPassword: explicitPassword,
            socketPath: socketPath
        )
        return client
    }

    func authenticateClientIfNeeded(
        _ client: SocketClient,
        explicitPassword: String?,
        socketPath: String,
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil
    ) throws {
        try Self.authenticateSocketClientIfNeeded(
            client,
            explicitPassword: explicitPassword,
            socketPath: socketPath,
            responseTimeout: responseTimeout,
            deadline: deadline
        )
    }

    static func authenticateSocketClientIfNeeded(
        _ client: SocketClient,
        explicitPassword: String?,
        socketPath: String,
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil
    ) throws {
        let socketPassword = SocketPasswordResolver.resolve(
            explicit: explicitPassword,
            socketPath: socketPath
        )
        client.configureAuthentication(password: socketPassword)
        try client.authenticateIfNeeded(responseTimeout: responseTimeout, deadline: deadline)
    }

    private func launchApp() throws {
        try runOpenTool(
            arguments: ["-a", appLaunchTarget()],
            failureMessage: String(localized: "cli.pathOpen.error.launchFailed", defaultValue: "Failed to launch cmux")
        )
    }

    private func activateApp() throws {
        try runOpenTool(
            arguments: ["-a", appLaunchTarget()],
            failureMessage: String(localized: "cli.pathOpen.error.activateFailed", defaultValue: "Failed to activate cmux")
        )
    }

    private func resolvedIDFormat(jsonOutput: Bool, raw: String?) throws -> CLIIDFormat {
        _ = jsonOutput
        if let parsed = try CLIIDFormat.parse(raw) {
            return parsed
        }
        return .refs
    }

    func sendV1Command(_ command: String, client: SocketClient) throws -> String {
        let response = try client.send(command: command)
        if response.hasPrefix("ERROR:") {
            throw CLIError(message: response)
        }
        return response
    }
    func formatIDs(
        _ object: Any,
        mode: CLIIDFormat,
        preservingIDKinds: Set<String> = []
    ) -> Any {
        switch object {
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in dict {
                out[k] = formatIDs(v, mode: mode, preservingIDKinds: preservingIDKinds)
            }
            switch mode {
            case .both:
                break
            case .refs:
                let ref = out["ref"] as? String ?? ""
                let components = ref.split(separator: ":", omittingEmptySubsequences: false)
                let preservesBareID = components.count == 2
                    && !components[1].isEmpty
                    && preservingIDKinds.contains(String(components[0]))
                if out["ref"] != nil && out["id"] != nil && !preservesBareID {
                    out.removeValue(forKey: "id")
                }
                let keys = Array(out.keys)
                for key in keys where key.hasSuffix("_id") {
                    let prefix = String(key.dropLast(3))
                    let preservesID = preservingIDKinds.contains { prefix == $0 || prefix.hasSuffix("_\($0)") }
                    if out["\(prefix)_ref"] != nil && !preservesID {
                        out.removeValue(forKey: key)
                    }
                }
                for key in keys where key.hasSuffix("_ids") {
                    let prefix = String(key.dropLast(4))
                    let preservesIDs = preservingIDKinds.contains { prefix == $0 || prefix.hasSuffix("_\($0)") }
                    if out["\(prefix)_refs"] != nil && !preservesIDs {
                        out.removeValue(forKey: key)
                    }
                }
            case .uuids:
                if out["id"] != nil && out["ref"] != nil {
                    out.removeValue(forKey: "ref")
                }
                let keys = Array(out.keys)
                for key in keys where key.hasSuffix("_ref") {
                    let prefix = String(key.dropLast(4))
                    if out["\(prefix)_id"] != nil {
                        out.removeValue(forKey: key)
                    }
                }
                for key in keys where key.hasSuffix("_refs") {
                    let prefix = String(key.dropLast(5))
                    if out["\(prefix)_ids"] != nil {
                        out.removeValue(forKey: key)
                    }
                }
            }
            return out

        case let array as [Any]:
            return array.map { formatIDs($0, mode: mode, preservingIDKinds: preservingIDKinds) }

        default:
            return object
        }
    }

    func formatWorkspaceInspectionIDs(
        _ object: Any,
        mode: CLIIDFormat,
        preserveStableIDs: Bool
    ) -> Any {
        formatIDs(object, mode: mode, preservingIDKinds: preserveStableIDs ? ["workspace"] : [])
    }

    func intFromAny(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private func doubleFromAny(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let f = value as? Float { return Double(f) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    func boolFromAny(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber {
            let numeric = number.doubleValue
            if numeric == 0 { return false }
            if numeric == 1 { return true }
            return nil
        }
        if let string = value as? String {
            return parseBoolString(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    func parseBoolString(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    }

    private func parsePositiveInt(_ raw: String?, label: String) throws -> Int? {
        guard let raw else { return nil }
        guard let value = Int(raw) else {
            throw CLIError(message: "\(label) must be an integer")
        }
        return value
    }

    private func isHandleRef(_ value: String) -> Bool {
        let pieces = value.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return false }
        let kind = String(pieces[0]).lowercased()
        guard ["window", "workspace", "pane", "surface"].contains(kind) else { return false }
        return Int(String(pieces[1])) != nil
    }

    func normalizeWindowHandle(_ raw: String?, client: SocketClient, allowCurrent: Bool = false) throws -> String? {
        guard let raw else {
            if !allowCurrent { return nil }
            let current = try client.sendV2(method: "window.current")
            return (current["window_ref"] as? String) ?? (current["window_id"] as? String)
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if isUUID(trimmed) {
            return trimmed
        }
        if isHandleRef(trimmed) {
            if let matched = try matchingWindowHandle(trimmed, client: client) {
                return matched
            }
            throw CLIError(message: "Window not found: \(trimmed)")
        }
        guard let wantedIndex = Int(trimmed) else {
            throw CLIError(message: "Invalid window handle: \(trimmed) (expected UUID, ref like window:1, or index)")
        }

        let listed = try client.sendV2(method: "window.list")
        let windows = listed["windows"] as? [[String: Any]] ?? []
        for item in windows where intFromAny(item["index"]) == wantedIndex {
            return (item["id"] as? String) ?? (item["ref"] as? String)
        }
        throw CLIError(message: "Window index not found")
    }

    private func matchingWindowHandle(_ handle: String, client: SocketClient) throws -> String? {
        let listed = try client.sendV2(method: "window.list")
        let windows = listed["windows"] as? [[String: Any]] ?? []
        for window in windows where windowHandleMatches(handle, item: window) {
            return (window["id"] as? String) ?? (window["ref"] as? String) ?? handle
        }
        return nil
    }

    private func windowHandleMatches(_ handle: String, item: [String: Any]) -> Bool {
        guard let target = normalizedHandleValue(handle) else { return false }
        for candidate in [item["id"] as? String, item["ref"] as? String] {
            guard let candidate = normalizedHandleValue(candidate) else { continue }
            if handlesMatch(target, candidate) {
                return true
            }
        }
        return false
    }

    func validatedWindowHandle(_ raw: String?, client: SocketClient) throws -> String? {
        guard let raw else { return nil }
        guard let normalized = try normalizeWindowHandle(raw, client: client) else { return nil }

        let listed = try client.sendV2(method: "window.list")
        let windows = listed["windows"] as? [[String: Any]] ?? []
        let found = windows.contains { item in
            windowHandleMatches(normalized, item: item)
        }
        guard found else {
            throw CLIError(message: "Window not found: \(raw)")
        }
        return normalized
    }

    func normalizeWorkspaceHandle(
        _ raw: String?,
        client: SocketClient,
        windowHandle: String? = nil,
        allowCurrent: Bool = false
    ) throws -> String? {
        guard let raw else {
            if !allowCurrent { return nil }
            // Prefer the caller's own workspace before the focused one (see
            // resolveWorkspaceId). After the !allowCurrent guard, so explicit-surface
            // routing (allowCurrent: false, resolves globally) is unaffected.
            if let callerWorkspaceId = callerWorkspaceIdFromEnvironment(windowHandle: windowHandle) {
                return callerWorkspaceId
            }
            let current: [String: Any]
            if let windowHandle {
                current = try client.sendV2(method: "workspace.current", params: ["window_id": windowHandle])
            } else {
                current = try client.sendV2(method: "workspace.current")
            }
            return (current["workspace_id"] as? String) ?? (current["workspace_ref"] as? String)
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if isUUID(trimmed) {
            return trimmed
        }
        if isHandleRef(trimmed) {
            // Resolve through the one shared resolver whether or not a window was named.
            // This used to short-circuit to `trimmed` when `windowHandle` was nil, so an
            // unresolvable ref reached the host as a `workspace_id` and came back as a
            // generic `not_found` naming a workspace the caller never typed, while the
            // same ref with `--window` failed here naming the ref itself.
            // `resolveWorkspaceId` still returns the ref unresolved when it cannot
            // enumerate windows, so a remote CLI relay keeps the old pass-through.
            return try resolveWorkspaceId(trimmed, client: client, windowHandle: windowHandle)
        }
        guard let wantedIndex = Int(trimmed) else {
            throw CLIError(message: "Invalid workspace handle: \(trimmed) (expected UUID, ref like workspace:1, or index)")
        }

        var params: [String: Any] = [:]
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        let listed = try client.sendV2(method: "workspace.list", params: params)
        let items = listed["workspaces"] as? [[String: Any]] ?? []
        for item in items where intFromAny(item["index"]) == wantedIndex {
            return (item["id"] as? String) ?? (item["ref"] as? String)
        }
        throw CLIError(message: "Workspace index not found")
    }

    func normalizePaneHandle(
        _ raw: String?,
        client: SocketClient,
        workspaceHandle: String? = nil,
        windowHandle: String? = nil,
        allowFocused: Bool = false
    ) throws -> String? {
        guard let raw else {
            if !allowFocused { return nil }
            if workspaceHandle != nil { return nil }
            let params: [String: Any] = windowHandle.map { ["window_id": $0] } ?? [:]
            let ident = try client.sendV2(method: "system.identify", params: params)
            let focused = ident["focused"] as? [String: Any] ?? [:]
            return (focused["pane_id"] as? String) ?? (focused["pane_ref"] as? String)
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if isUUID(trimmed) || isHandleRef(trimmed) {
            if let windowHandle {
                return try validatePaneHandleInWindow(
                    trimmed,
                    client: client,
                    workspaceHandle: workspaceHandle,
                    windowHandle: windowHandle
                )
            }
            return trimmed
        }
        guard let wantedIndex = Int(trimmed) else {
            throw CLIError(message: "Invalid pane handle: \(trimmed) (expected UUID, ref like pane:1, or index)")
        }

        var params: [String: Any] = [:]
        if let workspaceHandle {
            params["workspace_id"] = workspaceHandle
        }
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        let listed = try client.sendV2(method: "pane.list", params: params)
        let items = listed["panes"] as? [[String: Any]] ?? []
        for item in items where intFromAny(item["index"]) == wantedIndex {
            return (item["id"] as? String) ?? (item["ref"] as? String)
        }
        throw CLIError(message: "Pane index not found")
    }

    private func validatePaneHandleInWindow(
        _ paneHandle: String,
        client: SocketClient,
        workspaceHandle: String?,
        windowHandle: String
    ) throws -> String {
        if let workspaceHandle {
            if let matched = try matchingPaneHandleInWorkspace(
                paneHandle,
                client: client,
                workspaceHandle: workspaceHandle,
                windowHandle: windowHandle
            ) {
                return matched
            }
            throw CLIError(message: "Pane not found in window")
        }

        let listed = try client.sendV2(method: "workspace.list", params: ["window_id": windowHandle])
        let workspaces = listed["workspaces"] as? [[String: Any]] ?? []
        for workspace in workspaces {
            guard let workspaceHandle = (workspace["id"] as? String) ?? (workspace["ref"] as? String) else {
                continue
            }
            if let matched = try matchingPaneHandleInWorkspace(
                paneHandle,
                client: client,
                workspaceHandle: workspaceHandle,
                windowHandle: windowHandle
            ) {
                return matched
            }
        }
        throw CLIError(message: "Pane not found in window")
    }

    private func matchingPaneHandleInWorkspace(
        _ paneHandle: String,
        client: SocketClient,
        workspaceHandle: String,
        windowHandle: String
    ) throws -> String? {
        let listed = try client.sendV2(
            method: "pane.list",
            params: [
                "workspace_id": workspaceHandle,
                "window_id": windowHandle,
            ]
        )
        let panes = listed["panes"] as? [[String: Any]] ?? []
        for pane in panes where paneHandleMatches(paneHandle, item: pane) {
            return (pane["id"] as? String) ?? (pane["ref"] as? String) ?? paneHandle
        }
        return nil
    }

    private func paneHandleMatches(_ handle: String, item: [String: Any]) -> Bool {
        guard let target = normalizedHandleValue(handle) else { return false }
        for candidate in [item["id"] as? String, item["ref"] as? String] {
            guard let candidate = normalizedHandleValue(candidate) else { continue }
            if handlesMatch(target, candidate) {
                return true
            }
        }
        return false
    }

    private func handlesMatch(_ lhs: String, _ rhs: String) -> Bool {
        if let lhsUUID = UUID(uuidString: lhs),
           let rhsUUID = UUID(uuidString: rhs) {
            return lhsUUID == rhsUUID
        }
        return lhs.lowercased() == rhs.lowercased()
    }

    func normalizeSurfaceHandle(
        _ raw: String?,
        client: SocketClient,
        workspaceHandle: String? = nil,
        windowHandle: String? = nil,
        allowFocused: Bool = false
    ) throws -> String? {
        guard let raw else {
            if !allowFocused { return nil }
            if workspaceHandle != nil { return nil }
            let params: [String: Any] = windowHandle.map { ["window_id": $0] } ?? [:]
            let ident = try client.sendV2(method: "system.identify", params: params)
            let focused = ident["focused"] as? [String: Any] ?? [:]
            return (focused["surface_id"] as? String) ?? (focused["surface_ref"] as? String)
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if isUUID(trimmed) || isHandleRef(trimmed) {
            if let windowHandle {
                return try validateSurfaceHandleInWindow(
                    trimmed,
                    client: client,
                    workspaceHandle: workspaceHandle,
                    windowHandle: windowHandle
                )
            }
            return trimmed
        }
        guard let wantedIndex = Int(trimmed) else {
            throw CLIError(message: "Invalid surface handle: \(trimmed) (expected UUID, ref like surface:1, or index)")
        }

        var params: [String: Any] = [:]
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        if let workspaceHandle {
            params["workspace_id"] = workspaceHandle
        }
        let listed = try client.sendV2(method: "surface.list", params: params)
        let items = listed["surfaces"] as? [[String: Any]] ?? []
        for item in items where intFromAny(item["index"]) == wantedIndex {
            return (item["id"] as? String) ?? (item["ref"] as? String)
        }
        throw CLIError(message: "Surface index not found")
    }
    static func callerWorkspaceForSurfaceHandle(_ raw: String?, windowRaw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return windowRaw == nil && (trimmed.isEmpty || Int(trimmed) != nil) ? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] : nil
    }
    /// The workspace to pair with an explicit surface handle when the caller named no
    /// workspace or window.
    ///
    /// A pane keeps the `CMUX_WORKSPACE_ID` it started with after it moves to another
    /// workspace, so that value can name a workspace the surface has left. A UUID or
    /// `surface:<n>` ref names one surface wherever it is, so when the caller's
    /// workspace does not list it, this looks for the workspace that does. An index
    /// only means something inside a workspace and keeps the caller's. Outside cmux
    /// there is no caller workspace and nothing is looked up.
    func callerWorkspace(
        owningSurface raw: String?,
        windowRaw: String?,
        client: SocketClient
    ) -> String? {
        guard windowRaw == nil,
              let callerWorkspace = ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] else {
            return nil
        }
        let handle = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !callerWorkspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isUUID(handle) || (isHandleRef(handle) && handle.lowercased().hasPrefix("surface:")) else {
            return callerWorkspace
        }

        func lists(_ params: [String: Any]) -> Bool {
            guard let listed = try? client.sendV2(method: "surface.list", params: params) else {
                return false
            }
            let surfaces = listed["surfaces"] as? [[String: Any]] ?? []
            return surfaces.contains { surfaceHandleMatches(handle, item: $0) }
        }

        if let callerWorkspaceId = try? resolveWorkspaceId(callerWorkspace, client: client),
           lists(["workspace_id": callerWorkspaceId]) {
            return callerWorkspace
        }
        // A relay that cannot enumerate windows keeps the caller's workspace.
        let windows = (try? client.sendV2(method: "window.list"))?["windows"] as? [[String: Any]] ?? []
        for window in windows {
            guard let windowId = window["id"] as? String, !windowId.isEmpty else { continue }
            let listed = try? client.sendV2(method: "workspace.list", params: ["window_id": windowId])
            for workspace in listed?["workspaces"] as? [[String: Any]] ?? [] {
                guard let workspaceId = workspace["id"] as? String, !workspaceId.isEmpty else { continue }
                if lists(["workspace_id": workspaceId, "window_id": windowId]) {
                    return workspaceId
                }
            }
        }
        return callerWorkspace
    }
    private func validateSurfaceHandleInWindow(
        _ surfaceHandle: String,
        client: SocketClient,
        workspaceHandle: String?,
        windowHandle: String
    ) throws -> String {
        if let workspaceHandle {
            if let matched = try matchingSurfaceHandleInWorkspace(
                surfaceHandle,
                client: client,
                workspaceHandle: workspaceHandle,
                windowHandle: windowHandle
            ) {
                return matched
            }
            throw CLIError(message: "Surface not found in window")
        }

        let listed = try client.sendV2(method: "workspace.list", params: ["window_id": windowHandle])
        let workspaces = listed["workspaces"] as? [[String: Any]] ?? []
        for workspace in workspaces {
            guard let workspaceHandle = (workspace["id"] as? String) ?? (workspace["ref"] as? String) else {
                continue
            }
            if let matched = try matchingSurfaceHandleInWorkspace(
                surfaceHandle,
                client: client,
                workspaceHandle: workspaceHandle,
                windowHandle: windowHandle
            ) {
                return matched
            }
        }
        throw CLIError(message: "Surface not found in window")
    }

    private func matchingSurfaceHandleInWorkspace(
        _ surfaceHandle: String,
        client: SocketClient,
        workspaceHandle: String,
        windowHandle: String
    ) throws -> String? {
        let listed = try client.sendV2(
            method: "surface.list",
            params: [
                "workspace_id": workspaceHandle,
                "window_id": windowHandle,
            ]
        )
        let surfaces = listed["surfaces"] as? [[String: Any]] ?? []
        for surface in surfaces where surfaceHandleMatches(surfaceHandle, item: surface) {
            return (surface["id"] as? String) ?? (surface["ref"] as? String) ?? surfaceHandle
        }
        return nil
    }

    private func surfaceHandleMatches(_ handle: String, item: [String: Any]) -> Bool {
        guard let target = normalizedHandleValue(handle) else { return false }
        for candidate in [item["id"] as? String, item["ref"] as? String] {
            guard let candidate = normalizedHandleValue(candidate) else { continue }
            if handlesMatch(target, candidate) {
                return true
            }
        }
        return false
    }

    private func canonicalSurfaceHandleFromTabInput(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              String(pieces[0]).lowercased() == "tab",
              let ordinal = Int(String(pieces[1])) else {
            return trimmed
        }
        return "surface:\(ordinal)"
    }

    private func normalizeTabHandle(
        _ raw: String?,
        client: SocketClient,
        workspaceHandle: String? = nil,
        windowHandle: String? = nil,
        allowFocused: Bool = false
    ) throws -> String? {
        guard let raw else {
            return try normalizeSurfaceHandle(
                nil,
                client: client,
                workspaceHandle: workspaceHandle,
                windowHandle: windowHandle,
                allowFocused: allowFocused
            )
        }

        let canonical = canonicalSurfaceHandleFromTabInput(raw)
        return try normalizeSurfaceHandle(
            canonical,
            client: client,
            workspaceHandle: workspaceHandle,
            windowHandle: windowHandle,
            allowFocused: false
        )
    }

    private func displayTabHandle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              String(pieces[0]).lowercased() == "surface",
              let ordinal = Int(String(pieces[1])) else {
            return trimmed
        }
        return "tab:\(ordinal)"
    }

    func formatHandle(_ payload: [String: Any], kind: String, idFormat: CLIIDFormat) -> String? {
        let id = payload["\(kind)_id"] as? String
        let ref = payload["\(kind)_ref"] as? String
        switch idFormat {
        case .refs:
            return ref ?? id
        case .uuids:
            return id ?? ref
        case .both:
            if let ref, let id {
                return "\(ref) (\(id))"
            }
            return ref ?? id
        }
    }

    private func formatTabHandle(_ payload: [String: Any], idFormat: CLIIDFormat) -> String? {
        let id = (payload["tab_id"] as? String) ?? (payload["surface_id"] as? String)
        let refRaw = (payload["tab_ref"] as? String) ?? (payload["surface_ref"] as? String)
        let ref = displayTabHandle(refRaw)
        switch idFormat {
        case .refs:
            return ref ?? id
        case .uuids:
            return id ?? ref
        case .both:
            if let ref, let id {
                return "\(ref) (\(id))"
            }
            return ref ?? id
        }
    }

    private func formatCreatedTabHandle(_ payload: [String: Any], idFormat: CLIIDFormat) -> String? {
        let id = (payload["created_tab_id"] as? String) ?? (payload["created_surface_id"] as? String)
        let refRaw = (payload["created_tab_ref"] as? String) ?? (payload["created_surface_ref"] as? String)
        let ref = displayTabHandle(refRaw)
        switch idFormat {
        case .refs:
            return ref ?? id
        case .uuids:
            return id ?? ref
        case .both:
            if let ref, let id {
                return "\(ref) (\(id))"
            }
            return ref ?? id
        }
    }

    func printV2Payload(
        _ payload: [String: Any],
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        fallbackText: String
    ) {
        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
        } else {
            print(fallbackText)
        }
    }

    private func runSurfaceCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        guard let subcommand = commandArgs.first?.lowercased() else {
            throw CLIError(message: "surface requires a subcommand. Try: cmux surface ls, cmux surface open <resource>, cmux surface resume show --json")
        }
        switch subcommand {
        case "resume":
            try runSurfaceResumeCommand(
                commandArgs: Array(commandArgs.dropFirst()),
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride
            )
        case "size", "size-policy", "size-to-me", "size-counts", "participants",
             "disconnect-participant", "disconnect-others":
            // Shared terminal sizing (docs/shared-terminal-sizing.md).
            try runSurfaceSizingCommand(
                subcommand: subcommand,
                rest: Array(commandArgs.dropFirst()),
                client: client,
                jsonOutput: jsonOutput,
                windowOverride: windowOverride
            )
        default:
            throw CLIError(message: "Unsupported surface subcommand: \(subcommand)")
        }
    }

    private func runSurfaceResumeCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        let subcommand = commandArgs.first?.lowercased() ?? "show"
        let rest = commandArgs.first == nil ? [] : Array(commandArgs.dropFirst())
        switch subcommand {
        case "set":
            try validateSurfaceResumeValueOptions(
                rest,
                optionNames: Self.surfaceResumeSetValueOptions,
                context: "surface resume set"
            )
            let target = try surfaceResumeTarget(rest, client: client, windowOverride: windowOverride)
            var params = target.params
            let splitRemaining = splitAtArgumentTerminator(target.remaining)
            let (name, rem1) = parseOption(splitRemaining.options, name: "--name")
            let (kind, rem2) = parseOption(rem1, name: "--kind")
            let (checkpoint, rem3) = parseOption(rem2, name: "--checkpoint")
            let (checkpointID, rem4) = parseOption(rem3, name: "--checkpoint-id")
            let (source, rem5) = parseOption(rem4, name: "--source")
            let (cwd, rem6) = parseOption(rem5, name: "--cwd")
            let (shellCommand, rem7) = parseOption(rem6, name: "--shell")

            if let name { params["name"] = name }
            if let kind { params["kind"] = kind }
            if let checkpoint = checkpointID ?? checkpoint { params["checkpoint_id"] = checkpoint }
            params["source"] = source ?? "cli"
            params["cwd"] = cwd ?? ProcessInfo.processInfo.environment["PWD"] ?? FileManager.default.currentDirectoryPath

            let commandText: String
            if let shellCommand {
                if let unexpected = (rem7 + (splitRemaining.argv ?? [])).first {
                    throw CLIError(message: "surface resume set: unexpected argument '\(unexpected)' after --shell. Quote the full shell command or use -- <argv...>")
                }
                commandText = shellCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                if splitRemaining.argv != nil, let unexpected = rem7.first {
                    throw CLIError(message: "surface resume set: unexpected argument '\(unexpected)' before --")
                }
                let argv = splitRemaining.argv ?? rem7
                guard !argv.isEmpty else {
                    throw CLIError(message: "surface resume set requires --shell <command> or -- <argv...>")
                }
                commandText = argv.map(cliShellQuote).joined(separator: " ")
                var launchPayload: [String: Any] = [
                    "executable_path": argv[0],
                    "arguments": argv,
                    "source": "cli"
                ]
                if let cwd = params["cwd"] as? String {
                    launchPayload["working_directory"] = cwd
                }
                params["launch_command"] = launchPayload
            }
            guard !commandText.isEmpty else {
                throw CLIError(message: "surface resume set requires a non-empty command")
            }
            params["command"] = commandText

            let payload = try client.sendV2(method: "surface.resume.set", params: params)
            printV2Payload(
                publicSurfaceResumePayload(payload) as? [String: Any] ?? payload,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                fallbackText: "OK"
            )

        case "show", "get":
            try validateSurfaceResumeValueOptions(
                rest,
                optionNames: Self.surfaceResumeTargetValueOptions,
                context: "surface resume \(subcommand)"
            )
            let params = try surfaceResumeTarget(rest, client: client, windowOverride: windowOverride).params
            let payload = try client.sendV2(method: "surface.resume.get", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(publicSurfaceResumePayload(payload), mode: idFormat)))
            } else if let binding = payload["resume_binding"] as? [String: Any],
                      let command = binding["command"] as? String,
                      !command.isEmpty {
                let publicBinding = publicSurfaceResumePayload(binding) as? [String: Any]
                if let publicCommand = publicBinding?["command"] as? String {
                    print(publicCommand)
                } else {
                    print("null")
                }
            } else {
                print("No resume binding")
            }

        case "clear":
            try validateSurfaceResumeValueOptions(
                rest,
                optionNames: Self.surfaceResumeClearValueOptions,
                context: "surface resume clear"
            )
            let target = try surfaceResumeTarget(rest, client: client, windowOverride: windowOverride)
            var params = target.params
            let (checkpoint, rem1) = parseOption(target.remaining, name: "--checkpoint")
            let (checkpointID, rem2) = parseOption(rem1, name: "--checkpoint-id")
            let (source, remaining) = parseOption(rem2, name: "--source")
            if let unexpected = remaining.first {
                throw CLIError(message: "surface resume clear: unexpected argument '\(unexpected)'")
            }
            if let checkpoint = checkpointID ?? checkpoint { params["checkpoint_id"] = checkpoint }
            if let source { params["source"] = source }
            let payload = try client.sendV2(method: "surface.resume.clear", params: params)
            printV2Payload(
                publicSurfaceResumePayload(payload) as? [String: Any] ?? payload,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                fallbackText: "OK"
            )

        default:
            throw CLIError(message: "Unsupported surface resume subcommand: \(subcommand)")
        }
    }

    private func validateSurfaceResumeCommandValueOptionsBeforeSocket(
        command: String,
        commandArgs: [String]
    ) throws {
        if command == "surface" {
            guard commandArgs.first?.lowercased() == "resume" else { return }
            try validateSurfaceResumeCommandValueOptions(Array(commandArgs.dropFirst()))
            return
        }
        if command == "surface-resume" {
            try validateSurfaceResumeCommandValueOptions(commandArgs)
        }
    }

    private func validateSurfaceResumeCommandValueOptions(_ commandArgs: [String]) throws {
        let subcommand = commandArgs.first?.lowercased() ?? "show"
        let rest = commandArgs.first == nil ? [] : Array(commandArgs.dropFirst())
        switch subcommand {
        case "set":
            try validateSurfaceResumeValueOptions(
                rest,
                optionNames: Self.surfaceResumeSetValueOptions,
                context: "surface resume set"
            )
            try validateSurfaceResumeSetCommandTokensBeforeSocket(rest)
        case "show", "get":
            try validateSurfaceResumeValueOptions(
                rest,
                optionNames: Self.surfaceResumeTargetValueOptions,
                context: "surface resume \(subcommand)"
            )
        case "clear":
            try validateSurfaceResumeValueOptions(
                rest,
                optionNames: Self.surfaceResumeClearValueOptions,
                context: "surface resume clear"
            )
        default:
            return
        }
    }

    private func validateSurfaceResumeSetCommandTokensBeforeSocket(_ args: [String]) throws {
        let splitArgs = splitAtArgumentTerminator(args)
        let (_, rem1) = parseOption(splitArgs.options, name: "--workspace")
        let (_, rem2) = parseOption(rem1, name: "--surface")
        let (_, rem3) = parseOption(rem2, name: "--window")
        let (_, rem4) = parseOption(rem3, name: "--name")
        let (_, rem5) = parseOption(rem4, name: "--kind")
        let (_, rem6) = parseOption(rem5, name: "--checkpoint")
        let (_, rem7) = parseOption(rem6, name: "--checkpoint-id")
        let (_, rem8) = parseOption(rem7, name: "--source")
        let (_, rem9) = parseOption(rem8, name: "--cwd")
        let (shellCommand, remaining) = parseOption(rem9, name: "--shell")

        if shellCommand != nil, let unexpected = (remaining + (splitArgs.argv ?? [])).first {
            throw CLIError(message: "surface resume set: unexpected argument '\(unexpected)' after --shell. Quote the full shell command or use -- <argv...>")
        }
        if let unknownFlag = remaining.first(where: { $0.hasPrefix("-") && $0 != "-" }) {
            let knownFlags = Self.surfaceResumeSetValueOptions.sorted().joined(separator: ", ")
            throw CLIError(message: String(
                format: String(
                    localized: "cli.surfaceResume.set.error.unknownFlag",
                    defaultValue: "surface resume set: unknown flag '%1$@'. Known flags: %2$@. Use -- <argv...> for command arguments."
                ),
                unknownFlag,
                knownFlags
            ))
        }
        if splitArgs.argv != nil, let unexpected = remaining.first {
            throw CLIError(message: "surface resume set: unexpected argument '\(unexpected)' before --")
        }
    }

    private static let surfaceResumeTargetValueOptions: Set<String> = ["--workspace", "--surface", "--window"]
    private static let surfaceResumeSetValueOptions: Set<String> = surfaceResumeTargetValueOptions.union([
        "--name", "--kind", "--checkpoint", "--checkpoint-id", "--source", "--cwd", "--shell",
    ])
    private static let surfaceResumeClearValueOptions: Set<String> = surfaceResumeTargetValueOptions.union([
        "--checkpoint", "--checkpoint-id", "--source",
    ])

    private func validateSurfaceResumeValueOptions(
        _ args: [String],
        optionNames: Set<String>,
        context: String
    ) throws {
        var pastTerminator = false
        for (index, arg) in args.enumerated() {
            if pastTerminator {
                continue
            }
            if arg == "--" {
                pastTerminator = true
                continue
            }
            guard optionNames.contains(arg) else { continue }
            guard index + 1 < args.count else {
                throw CLIError(message: "\(context): \(arg) requires a value")
            }
            let value = args[index + 1]
            guard value != "--",
                  !optionNames.contains(value),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIError(message: "\(context): \(arg) requires a value")
            }
        }
    }

    struct SurfaceResumeTarget {
        var params: [String: Any]
        var remaining: [String]
    }

    private func splitAtArgumentTerminator(_ args: [String]) -> (options: [String], argv: [String]?) {
        guard let delimiterIndex = args.firstIndex(of: "--") else {
            return (args, nil)
        }
        let argvStart = args.index(after: delimiterIndex)
        return (Array(args[..<delimiterIndex]), Array(args[argvStart...]))
    }

    func surfaceResumeTarget(
        _ args: [String],
        client: SocketClient,
        windowOverride: String?
    ) throws -> SurfaceResumeTarget {
        let splitArgs = splitAtArgumentTerminator(args)
        let (workspaceOpt, rem1) = parseOption(splitArgs.options, name: "--workspace")
        let (surfaceOpt, rem2) = parseOption(rem1, name: "--surface")
        let (windowOpt, remaining) = parseOption(rem2, name: "--window")
        let windowRaw = windowOpt ?? windowOverride
        let env = ProcessInfo.processInfo.environment
        let usesImplicitSurface = surfaceOpt == nil
            && windowRaw == nil
            && env["CMUX_SURFACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let shouldUseEnvWorkspace = surfaceOpt == nil
            && !usesImplicitSurface
            && windowRaw == nil
        let workspaceRaw = workspaceOpt ?? (shouldUseEnvWorkspace ? env["CMUX_WORKSPACE_ID"] : nil)
        let surfaceRaw = surfaceOpt ?? (workspaceOpt == nil && windowRaw == nil ? env["CMUX_SURFACE_ID"] : nil)
        var params: [String: Any] = [:]
        let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
        if let windowHandle { params["window_id"] = windowHandle }
        let workspaceId = try normalizeWorkspaceHandle(workspaceRaw, client: client, windowHandle: windowHandle)
        if let workspaceId { params["workspace_id"] = workspaceId }
        let surfaceId = try normalizeSurfaceHandle(
            surfaceRaw,
            client: client,
            workspaceHandle: workspaceId,
            windowHandle: windowHandle
        )
        if let surfaceId { params["surface_id"] = surfaceId }
        let remainingWithArgv = remaining + (splitArgs.argv.map { ["--"] + $0 } ?? [])
        return SurfaceResumeTarget(params: params, remaining: remainingWithArgv)
    }

    private func cliShellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func debugString(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return String(describing: value)
    }

    private func trimmedDebugString(_ value: Any?) -> String? {
        guard let string = debugString(value)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty else {
            return nil
        }
        return string
    }

    private func debugBool(_ value: Any?) -> Bool? {
        boolFromAny(value)
    }

    private func debugFlag(_ value: Any?) -> String {
        guard let bool = debugBool(value) else { return "nil" }
        return bool ? "1" : "0"
    }

    private func formatDebugRect(_ value: Any?) -> String? {
        guard let rect = value as? [String: Any],
              let x = doubleFromAny(rect["x"]),
              let y = doubleFromAny(rect["y"]),
              let width = doubleFromAny(rect["width"]),
              let height = doubleFromAny(rect["height"]) else {
            return nil
        }
        return String(format: "{%.1f,%.1f %.1fx%.1f}", x, y, width, height)
    }

    private func formatDebugPorts(_ value: Any?) -> String {
        guard let array = value as? [Any], !array.isEmpty else { return "[]" }
        let ports = array
            .compactMap { intFromAny($0) }
            .map(String.init)
        return ports.isEmpty ? "[]" : ports.joined(separator: ",")
    }

    private func formatDebugList(_ value: Any?) -> String? {
        guard let array = value as? [Any], !array.isEmpty else { return nil }
        let items = array.compactMap { item -> String? in
            if let string = item as? String {
                return string
            }
            return debugString(item)
        }
        guard !items.isEmpty else { return nil }
        return items.joined(separator: ">")
    }

    private func formatDebugAge(_ value: Any?) -> String? {
        guard let seconds = doubleFromAny(value) else { return nil }
        return String(format: "%.3fs", seconds)
    }

    private func formatDebugTerminalsPayload(_ payload: [String: Any], idFormat: CLIIDFormat) -> String {
        let terminals = payload["terminals"] as? [[String: Any]] ?? []
        guard !terminals.isEmpty else { return "No terminal surfaces" }

        return terminals.map { item in
            let index = intFromAny(item["index"]) ?? 0
            let surface = formatHandle(item, kind: "surface", idFormat: idFormat) ?? "?"
            let window = formatHandle(item, kind: "window", idFormat: idFormat) ?? "nil"
            let workspace = formatHandle(item, kind: "workspace", idFormat: idFormat) ?? "nil"
            let pane = formatHandle(item, kind: "pane", idFormat: idFormat) ?? "nil"
            let bonsplitTab = debugString(item["bonsplit_tab_id"]) ?? "nil"
            let lastKnownWorkspace = debugString(item["last_known_workspace_ref"]) ?? debugString(item["last_known_workspace_id"]) ?? "nil"
            let titleSuffix: String = {
                guard let title = debugString(item["surface_title"]), !title.isEmpty else { return "" }
                let escaped = title.replacingOccurrences(of: "\"", with: "\\\"")
                return " \"\(escaped)\""
            }()
            let branchLabel: String = {
                guard let branch = debugString(item["git_branch"]), !branch.isEmpty else { return "nil" }
                return debugBool(item["git_dirty"]) == true ? "\(branch)*" : branch
            }()
            let teardownLabel: String = {
                guard debugBool(item["teardown_requested"]) == true else { return "nil" }
                let reason = debugString(item["teardown_requested_reason"]) ?? "requested"
                let age = formatDebugAge(item["teardown_requested_age_seconds"]) ?? "unknown"
                return "\(reason)@\(age)"
            }()
            let portalHostLabel: String = {
                let hostId = debugString(item["portal_host_id"]) ?? "nil"
                let area = doubleFromAny(item["portal_host_area"]).map { String(format: "%.1f", $0) } ?? "nil"
                let inWindow = debugFlag(item["portal_host_in_window"])
                return "\(hostId)/win=\(inWindow)/area=\(area)"
            }()
            let windowMetaLabel: String = {
                let title = debugString(item["window_title"]) ?? "nil"
                let windowClass = debugString(item["window_class"]) ?? "nil"
                let controllerClass = debugString(item["window_controller_class"]) ?? "nil"
                let delegateClass = debugString(item["window_delegate_class"]) ?? "nil"
                return "title=\(title) class=\(windowClass) controller=\(controllerClass) delegate=\(delegateClass)"
            }()

            let line1 =
                "[\(index)] \(surface)\(titleSuffix) " +
                "mapped=\(debugFlag(item["mapped"])) tree=\(debugFlag(item["tree_visible"])) " +
                "window=\(window) workspace=\(workspace) pane=\(pane) bonsplitTab=\(bonsplitTab) " +
                "ctx=\(debugString(item["surface_context"]) ?? "nil")"

            let line2 =
                "    runtime=\(debugFlag(item["runtime_surface_ready"])) " +
                "focused=\(debugFlag(item["surface_focused"])) " +
                "selected=\(debugFlag(item["surface_selected_in_pane"])) " +
                "pinned=\(debugFlag(item["surface_pinned"])) " +
                "terminal=\(debugString(item["terminal_object_ptr"]) ?? "nil") " +
                "hosted=\(debugString(item["hosted_view_ptr"]) ?? "nil") " +
                "ghostty=\(debugString(item["ghostty_surface_ptr"]) ?? "nil") " +
                "portal=\(debugString(item["portal_binding_state"]) ?? "nil")#\(debugString(item["portal_binding_generation"]) ?? "nil") " +
                "teardown=\(teardownLabel)"

            let line3 =
                "    tty=\(debugString(item["tty"]) ?? "nil") " +
                "cwd=\(debugString(item["current_directory"]) ?? debugString(item["requested_working_directory"]) ?? "nil") " +
                "branch=\(branchLabel) " +
                "ports=\(formatDebugPorts(item["listening_ports"])) " +
                "visible=\(debugFlag(item["hosted_view_visible_in_ui"])) " +
                "inWindow=\(debugFlag(item["hosted_view_in_window"])) " +
                "superview=\(debugFlag(item["hosted_view_has_superview"])) " +
                "hidden=\(debugFlag(item["hosted_view_hidden"])) " +
                "ancestorHidden=\(debugFlag(item["hosted_view_hidden_or_ancestor_hidden"])) " +
                "firstResponder=\(debugFlag(item["surface_view_first_responder"])) " +
                "windowNum=\(debugString(item["window_number"]) ?? "nil") " +
                "windowKey=\(debugFlag(item["window_key"])) " +
                "frame=\(formatDebugRect(item["hosted_view_frame_in_window"]) ?? "nil")"

            let line4 =
                "    created=\(formatDebugAge(item["surface_age_seconds"]) ?? "nil") " +
                "runtimeCreated=\(formatDebugAge(item["runtime_surface_age_seconds"]) ?? "nil") " +
                "lastWorkspace=\(lastKnownWorkspace) " +
                "initialCommand=\(debugString(item["initial_command"]) ?? "nil") " +
                "portalHost=\(portalHostLabel)"

            let line5 =
                "    window=\(windowMetaLabel) " +
                "chain=\(formatDebugList(item["hosted_view_superview_chain"]) ?? "nil")"

            return [line1, line2, line3, line4, line5].joined(separator: "\n")
        }
        .joined(separator: "\n")
    }

    /// The `reorder-workspace` options that consume the following argument, so a
    /// positional workspace selector is not confused with one of their values.
    private static let reorderWorkspaceValueOptions: Set<String> = [
        "--workspace", "--window", "--index",
        "--before", "--before-workspace", "--after", "--after-workspace",
    ]

    private func runReorderWorkspace(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        try rejectUnexpectedArguments(
            commandArgs,
            commandName: "reorder-workspace",
            valueOptions: Self.reorderWorkspaceValueOptions,
            flags: ["--dry-run"],
            maxPositionals: optionValue(commandArgs, name: "--workspace") == nil ? 1 : 0
        )
        let workspaceRaw = optionValue(commandArgs, name: "--workspace")
            ?? firstPositionalArgument(commandArgs, valueOptions: Self.reorderWorkspaceValueOptions)
        guard let workspaceRaw else {
            throw CLIError(message: "reorder-workspace requires --workspace <id|ref|index>")
        }

        let windowRaw = optionValue(commandArgs, name: "--window")
        let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
        let workspaceHandle = try normalizeWorkspaceHandle(workspaceRaw, client: client, windowHandle: windowHandle)

        let beforeRaw = optionValue(commandArgs, name: "--before") ?? optionValue(commandArgs, name: "--before-workspace")
        let afterRaw = optionValue(commandArgs, name: "--after") ?? optionValue(commandArgs, name: "--after-workspace")
        let beforeHandle = try normalizeWorkspaceHandle(beforeRaw, client: client, windowHandle: windowHandle)
        let afterHandle = try normalizeWorkspaceHandle(afterRaw, client: client, windowHandle: windowHandle)

        var params: [String: Any] = [:]
        if let workspaceHandle { params["workspace_id"] = workspaceHandle }
        if let beforeHandle { params["before_workspace_id"] = beforeHandle }
        if let afterHandle { params["after_workspace_id"] = afterHandle }
        if let indexRaw = optionValue(commandArgs, name: "--index") {
            guard let index = Int(indexRaw) else {
                throw CLIError(message: "--index must be an integer")
            }
            params["index"] = index
        }
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        let dryRun = hasFlag(commandArgs, name: "--dry-run")
        if dryRun {
            params["dry_run"] = true
        }

        let payload = try client.sendV2(method: "workspace.reorder", params: params)
        let summary = dryRun
            ? reorderResultLines(payload, idFormat: idFormat, dryRun: true).joined(separator: "\n")
            : "OK workspace=\(formatHandle(payload, kind: "workspace", idFormat: idFormat) ?? "unknown") window=\(formatHandle(payload, kind: "window", idFormat: idFormat) ?? "unknown") index=\(payload["index"] ?? "?")"
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: summary)
    }

    private func runReorderWorkspaces(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        try rejectUnexpectedArguments(
            commandArgs,
            commandName: "reorder-workspaces",
            valueOptions: ["--order", "--window"],
            flags: ["--dry-run"],
            maxPositionals: 0
        )
        guard let orderRaw = optionValue(commandArgs, name: "--order") else {
            throw CLIError(message: String(
                localized: "cli.reorderWorkspaces.error.missingOrder",
                defaultValue: "reorder-workspaces requires --order <id|ref|index>,<id|ref|index>,..."
            ))
        }

        let rawRefs = orderRaw
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !rawRefs.isEmpty else {
            throw CLIError(message: String(
                localized: "cli.reorderWorkspaces.error.emptyOrder",
                defaultValue: "reorder-workspaces requires at least one workspace in --order"
            ))
        }
        guard !rawRefs.contains(where: \.isEmpty) else {
            throw CLIError(message: String(
                localized: "cli.reorderWorkspaces.error.emptyOrderItem",
                defaultValue: "reorder-workspaces --order cannot contain empty workspace refs"
            ))
        }

        let windowRaw = optionValue(commandArgs, name: "--window")
        let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
        let workspaceHandles = try rawRefs.map { rawRef in
            guard let workspaceHandle = try normalizeWorkspaceHandle(rawRef, client: client, windowHandle: windowHandle) else {
                let messageFormat = String(
                    localized: "cli.reorderWorkspaces.error.workspaceNotFound",
                    defaultValue: "Workspace not found: %@"
                )
                throw CLIError(message: String(format: messageFormat, rawRef))
            }
            return workspaceHandle
        }

        var params: [String: Any] = ["workspace_ids": workspaceHandles]
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        let dryRun = hasFlag(commandArgs, name: "--dry-run")
        if dryRun {
            params["dry_run"] = true
        }

        let payload = try client.sendV2(method: "workspace.reorder_many", params: params)
        let summary = reorderResultLines(payload, idFormat: idFormat, dryRun: dryRun).joined(separator: "\n")
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: summary)
    }

    private func reorderResultLines(
        _ payload: [String: Any],
        idFormat: CLIIDFormat,
        dryRun: Bool
    ) -> [String] {
        let planItems = payload["plan"] as? [[String: Any]] ?? [payload]
        let lineFormat = dryRun
            ? String(
                localized: "cli.reorderWorkspaces.result.planLine",
                defaultValue: "OK plan workspace=%@ window=%@ index=%@"
            )
            : String(
                localized: "cli.reorderWorkspaces.result.appliedLine",
                defaultValue: "OK workspace=%@ window=%@ index=%@"
            )
        return planItems.map { item in
            let workspace = formatHandle(item, kind: "workspace", idFormat: idFormat) ?? "unknown"
            let window = formatHandle(item, kind: "window", idFormat: idFormat) ?? "unknown"
            let index = item["to_index"] ?? item["index"] ?? "?"
            return String(format: lineFormat, workspace, window, String(describing: index))
        }
    }

    private func runSimulateSidebarDrag(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        let windowRaw = optionValue(commandArgs, name: "--window")
        let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
        guard let windowHandle else {
            throw CLIError(message: "simulate-sidebar-drag requires --window <id|ref|index>")
        }
        guard let fromRaw = optionValue(commandArgs, name: "--from") else {
            throw CLIError(message: "simulate-sidebar-drag requires --from <workspace id|ref|index>")
        }
        guard let toRaw = optionValue(commandArgs, name: "--to") else {
            throw CLIError(message: "simulate-sidebar-drag requires --to <workspace id|ref|index>")
        }
        let fromHandle = try normalizeWorkspaceHandle(fromRaw, client: client, windowHandle: windowHandle)
        let toHandle = try normalizeWorkspaceHandle(toRaw, client: client, windowHandle: windowHandle)
        guard let fromHandle, let toHandle else {
            throw CLIError(message: "simulate-sidebar-drag could not resolve --from / --to to workspace ids")
        }

        var params: [String: Any] = [
            "window_id": windowHandle,
            "from_tab_id": fromHandle,
            "to_tab_id": toHandle
        ]
        var requestedDurationMs = 1000  // matches server default
        var requestedSteps: Int?
        if let durationRaw = optionValue(commandArgs, name: "--duration-ms") {
            guard let duration = Int(durationRaw), duration > 0 else {
                throw CLIError(message: "--duration-ms must be a positive integer")
            }
            params["duration_ms"] = duration
            requestedDurationMs = duration
        }
        if let stepsRaw = optionValue(commandArgs, name: "--steps") {
            guard let steps = Int(stepsRaw), steps > 0 else {
                throw CLIError(message: "--steps must be a positive integer")
            }
            params["steps"] = steps
            requestedSteps = steps
        }

        // The handler blocks until the simulated drag completes
        // (duration_ms in the common path; longer when --steps > path
        // length because the per-step interval has a 1ms minimum). The
        // default 15s socket response timeout would abort long profiling
        // runs while the app keeps simulating. Allow generous slack.
        let stepBasedMinMs = (requestedSteps ?? 0)  // server enforces 1ms min interval
        let expectedRuntimeMs = max(requestedDurationMs, stepBasedMinMs)
        let responseTimeout = max(30.0, Double(expectedRuntimeMs) / 1000.0 + 10.0)

        let payload = try client.sendV2(
            method: "debug.sidebar.simulate_drag",
            params: params,
            responseTimeout: responseTimeout
        )
        let summary = "OK steps=\(payload["steps"] ?? "?") duration_ms=\(payload["duration_ms"] ?? "?") edge=\(payload["edge"] ?? "?")"
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: summary)
    }

    private func runWorkspaceAction(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        let (workspaceOpt, rem0) = parseOption(commandArgs, name: "--workspace")
        let (actionOpt, rem1) = parseOption(rem0, name: "--action")
        let (titleOpt, rem2) = parseOption(rem1, name: "--title")
        let (colorOpt, rem3) = parseOption(rem2, name: "--color")
        let (descriptionOpt, rem4) = parseOption(rem3, name: "--description")
        let (windowOpt, rem5) = parseOption(rem4, name: "--window")

        var positional = rem5.filter { $0 != "--force" }
        let actionRaw: String
        if let actionOpt {
            actionRaw = actionOpt
        } else if let first = positional.first {
            actionRaw = first
            positional.removeFirst()
        } else {
            throw CLIError(message: "workspace-action requires --action <name>")
        }

        if let unknown = positional.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: "workspace-action: unknown flag '\(unknown)'")
        }

        let action = actionRaw.lowercased().replacingOccurrences(of: "-", with: "_")
        let windowRaw = windowOpt ?? windowOverride
        let workspaceArg = workspaceOpt ?? (windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] : nil)
        let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
        let workspaceId = try normalizeWorkspaceHandle(
            workspaceArg,
            client: client,
            windowHandle: windowHandle,
            allowCurrent: true
        )

        let inferredPositionalRaw = positional.joined(separator: " ")
        let inferredPositional = inferredPositionalRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (titleOpt ?? (action == "rename" && !inferredPositional.isEmpty ? inferredPositional : nil))?.trimmingCharacters(in: .whitespacesAndNewlines)

        if action == "rename", (title?.isEmpty ?? true) {
            throw CLIError(message: "workspace-action rename requires --title <text> (or a trailing title)")
        }

        let color = (
            colorOpt ?? (action == "set_color" ? (inferredPositional.isEmpty ? nil : inferredPositional) : nil)
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        if action == "set_color", (color?.isEmpty ?? true) {
            throw CLIError(message: "workspace-action set-color requires --color <name|#hex> (or a trailing color)")
        }

        let description = (
            descriptionOpt ?? (action == "set_description" && !inferredPositional.isEmpty ? inferredPositionalRaw : nil)
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        if action == "set_description", (description?.isEmpty ?? true) {
            throw CLIError(message: "workspace-action set-description requires --description <text> (or trailing text)")
        }

        var params: [String: Any] = ["action": action]
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        if let workspaceId {
            params["workspace_id"] = workspaceId
        }
        if let title, !title.isEmpty {
            params["title"] = title
        }
        if let color, !color.isEmpty {
            params["color"] = color
        }
        if let description, !description.isEmpty {
            params["description"] = description
        }
        params["force"] = commandArgs.contains("--force")

        let payload = try client.sendV2(method: "workspace.action", params: params)
        var summaryParts = ["OK", "action=\(action)"]
        if let workspaceHandle = formatHandle(payload, kind: "workspace", idFormat: idFormat) {
            summaryParts.append("workspace=\(workspaceHandle)")
        }
        if let windowHandle = formatHandle(payload, kind: "window", idFormat: idFormat) {
            summaryParts.append("window=\(windowHandle)")
        }
        if let closed = payload["closed"] {
            summaryParts.append("closed=\(closed)")
        }
        if let index = payload["index"] {
            summaryParts.append("index=\(index)")
        }
        if let color = payload["color"] as? String {
            summaryParts.append("color=\(color)")
        }
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: summaryParts.joined(separator: " "))
    }

    func runTabAction(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        let (workspaceOpt, rem0) = parseOption(commandArgs, name: "--workspace")
        let (tabOpt, rem1) = parseOption(rem0, name: "--tab")
        let (surfaceOpt, rem2) = parseOption(rem1, name: "--surface")
        let (actionOpt, rem3) = parseOption(rem2, name: "--action")
        let (titleOpt, rem4) = parseOption(rem3, name: "--title")
        let (urlOpt, rem5) = parseOption(rem4, name: "--url")
        let (focusOpt, rem6) = parseOption(rem5, name: "--focus")
        let (windowOpt, rem7) = parseOption(rem6, name: "--window")

        var positional = rem7.filter { $0 != "--force" }
        let actionRaw: String
        if let actionOpt {
            actionRaw = actionOpt
        } else if let first = positional.first {
            actionRaw = first
            positional.removeFirst()
        } else {
            throw CLIError(message: "tab-action requires --action <name>")
        }

        if let unknown = positional.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: "tab-action: unknown flag '\(unknown)'")
        }

        let action = actionRaw.lowercased().replacingOccurrences(of: "-", with: "_")
        let windowRaw = windowOpt ?? windowOverride
        let tabArg = tabOpt
            ?? surfaceOpt
            ?? (workspaceOpt == nil && windowRaw == nil
                ? (ProcessInfo.processInfo.environment["CMUX_TAB_ID"] ?? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"])
                : nil)
        let workspaceArg = workspaceOpt
            ?? callerWorkspace(
                owningSurface: tabArg.map(canonicalSurfaceHandleFromTabInput),
                windowRaw: windowRaw,
                client: client
            )

        let windowHandle = try normalizeWindowHandle(windowRaw, client: client)
        let workspaceId = try normalizeWorkspaceHandle(
            workspaceArg,
            client: client,
            windowHandle: windowHandle,
            allowCurrent: true
        )
        // If a workspace is explicitly targeted and no tab/surface is provided, let server-side
        // tab.action resolve that workspace's focused tab instead of using global focus.
        let allowFocusedFallback = (workspaceId == nil)
        let surfaceId = try normalizeTabHandle(
            tabArg,
            client: client,
            workspaceHandle: workspaceId,
            windowHandle: windowHandle,
            allowFocused: allowFocusedFallback
        )

        let inferredTitle = positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (titleOpt ?? (inferredTitle.isEmpty ? nil : inferredTitle))?.trimmingCharacters(in: .whitespacesAndNewlines)

        if action == "rename", (title?.isEmpty ?? true) {
            throw CLIError(message: "tab-action rename requires --title <text> (or a trailing title)")
        }

        var params: [String: Any] = ["action": action]
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        if let workspaceId {
            params["workspace_id"] = workspaceId
        }
        if let surfaceId {
            params["surface_id"] = surfaceId
        }
        if let title, !title.isEmpty {
            params["title"] = title
        }
        if let urlOpt, !urlOpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["url"] = urlOpt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        params["force"] = commandArgs.contains("--force")
        try applyTabActionFocusOption(focusOpt, to: &params)
        let payload = try client.sendV2(method: "tab.action", params: params)
        var summaryParts = ["OK", "action=\(action)"]
        if let tabHandle = formatTabHandle(payload, idFormat: idFormat) { summaryParts.append("tab=\(tabHandle)") }
        if let workspaceHandle = formatHandle(payload, kind: "workspace", idFormat: idFormat) { summaryParts.append("workspace=\(workspaceHandle)") }
        if let closed = payload["closed"] { summaryParts.append("closed=\(closed)") }
        if let enabled = payload["full_width_tab_mode"] { summaryParts.append("full_width_tab_mode=\(enabled)") }
        if let created = formatCreatedTabHandle(payload, idFormat: idFormat) { summaryParts.append("created=\(created)") }
        appendCreatedWorkspaceSummaryParts(from: payload, idFormat: idFormat, to: &summaryParts)
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: summaryParts.joined(separator: " "))
    }
    private enum WorkspaceRenameCommandMode {
        case legacy
        case namespace
    }

    private func runWorkspaceListCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        preserveStableIDs: Bool,
        windowOverride: String?
    ) throws {
        var params: [String: Any] = [:]
        try applyWindowOrCallerContext(
            to: &params,
            client: client,
            windowRaw: windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride)
        )
        let payload = try client.sendV2(method: "workspace.list", params: params)
        if jsonOutput {
            print(jsonString(formatWorkspaceInspectionIDs(
                payload,
                mode: idFormat,
                preserveStableIDs: preserveStableIDs
            )))
        } else {
            let workspaces = payload["workspaces"] as? [[String: Any]] ?? []
            if workspaces.isEmpty {
                print("No workspaces")
            } else {
                for ws in workspaces {
                    let selected = (ws["selected"] as? Bool) == true
                    let handle = textHandle(ws, idFormat: idFormat)
                    let title = (ws["title"] as? String) ?? ""
                    let remoteTag: String = {
                        guard let remote = ws["remote"] as? [String: Any],
                              (remote["enabled"] as? Bool) == true else {
                            return ""
                        }
                        let transport = (remote["transport"] as? String) ?? "remote"
                        let state = (remote["state"] as? String) ?? "unknown"
                        return "  [\(transport):\(state)]"
                    }()
                    let prefix = selected ? "* " : "  "
                    let selTag = selected ? "  [selected]" : ""
                    let titlePart = title.isEmpty ? "" : "  \(title)"
                    print("\(prefix)\(handle)\(titlePart)\(remoteTag)\(selTag)")
                }
            }
        }
    }

    /// Parses repeatable `--env KEY=VALUE` / `--env=KEY=VALUE` and
    /// `--env-file PATH` / `--env-file=PATH` flags out of `args`, returning the
    /// ordered env-file paths, the ordered `KEY=VALUE` pairs, and the remaining
    /// unparsed args. Files are applied before pairs by the builder so an explicit
    /// `--env` overrides a value from a file.
    func parseWorkspaceEnvOptions(
        _ args: [String]
    ) -> (envFiles: [String], envPairs: [String], remaining: [String]) {
        var envFiles: [String] = []
        var envPairs: [String] = []
        var remaining: [String] = []
        var skipNext = false
        var pastTerminator = false
        for (idx, arg) in args.enumerated() {
            if skipNext {
                skipNext = false
                continue
            }
            if arg == "--" {
                pastTerminator = true
                remaining.append(arg)
                continue
            }
            if !pastTerminator {
                if arg == "--env", idx + 1 < args.count {
                    envPairs.append(args[idx + 1])
                    skipNext = true
                    continue
                }
                if arg.hasPrefix("--env=") {
                    envPairs.append(String(arg.dropFirst("--env=".count)))
                    continue
                }
                if arg == "--env-file", idx + 1 < args.count {
                    envFiles.append(args[idx + 1])
                    skipNext = true
                    continue
                }
                if arg.hasPrefix("--env-file=") {
                    envFiles.append(String(arg.dropFirst("--env-file=".count)))
                    continue
                }
            }
            remaining.append(arg)
        }
        return (envFiles, envPairs, remaining)
    }

    /// Builds the workspace environment dict from `--env-file` paths (applied
    /// first, in order) and `--env KEY=VALUE` pairs (applied after, so they
    /// override files). Env files use `KEY=VALUE` lines; blank lines and lines
    /// starting with `#` are ignored, an optional leading `export ` is stripped,
    /// and matching surrounding quotes on a file value are removed. Command-line
    /// `--env` values are taken verbatim (the shell already handled quoting).
    func buildWorkspaceEnvironment(
        envFiles: [String],
        envPairs: [String],
        commandName: String
    ) throws -> [String: String] {
        var env: [String: String] = [:]
        for path in envFiles {
            let resolved = resolvePath(path)
            let contents: String
            do {
                contents = try String(contentsOfFile: resolved, encoding: .utf8)
            } catch {
                throw CLIError(message: String(
                    format: String(
                        localized: "cli.workspace.envFile.error.readFailed",
                        defaultValue: "%@: could not read --env-file '%@': %@"
                    ),
                    locale: .current,
                    commandName,
                    path,
                    String(describing: error)
                ))
            }
            for rawLine in contents.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
                var line = String(rawLine).trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                if line.hasPrefix("export ") {
                    line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
                }
                let (key, value) = try parseEnvAssignment(line, source: "--env-file '\(path)'", commandName: commandName)
                env[key] = unquoteEnvValue(value)
            }
        }
        for pair in envPairs {
            let (key, value) = try parseEnvAssignment(pair, source: "--env", commandName: commandName)
            env[key] = value
        }
        return env
    }

    /// Splits a `KEY=VALUE` assignment on the first `=`. The key is trimmed and
    /// must be non-empty; the value is returned unmodified (callers decide whether
    /// to unquote).
    func parseEnvAssignment(
        _ raw: String,
        source: String,
        commandName: String
    ) throws -> (String, String) {
        guard let eq = raw.firstIndex(of: "=") else {
            throw CLIError(message: String(
                format: String(
                    localized: "cli.workspace.env.error.invalidAssignment",
                    defaultValue: "%@: %@ entry '%@' must be in KEY=VALUE form"
                ),
                locale: .current,
                commandName,
                source,
                raw
            ))
        }
        let key = String(raw[..<eq]).trimmingCharacters(in: .whitespaces)
        let value = String(raw[raw.index(after: eq)...])
        guard !key.isEmpty else {
            throw CLIError(message: String(
                format: String(
                    localized: "cli.workspace.env.error.emptyKey",
                    defaultValue: "%@: %@ entry '%@' has an empty key"
                ),
                locale: .current,
                commandName,
                source,
                raw
            ))
        }
        return (key, value)
    }

    /// Removes a single matching pair of surrounding single or double quotes from
    /// an env-file value.
    func unquoteEnvValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2,
           (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) ||
           (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    /// Masks a secret env value for display. Short values are fully masked so a
    /// brief secret isn't mostly revealed; longer ones keep a 2-character hint.
    /// The mask is fixed-width so the value's length isn't leaked.
    static func maskedEnvValue(_ value: String) -> String {
        if value.isEmpty { return "" }
        guard value.count > 6 else { return "••••" }
        return "\(value.prefix(2))••••"
    }

    /// `cmux workspace env [<handle>] [--mask]` — print a workspace's configured
    /// environment variables (issue #5995). Resolves the positional/`--workspace`
    /// handle, falling back to the selected workspace. `--mask` redacts values so
    /// secrets aren't echoed in full.
    private func runWorkspaceEnvCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        var rest = commandArgs
        let mask = rest.contains("--mask")
        rest.removeAll { $0 == "--mask" }

        let (workspaceArg, rem0) = parseOption(rest, name: "--workspace")
        let (_, rem1) = parseOption(rem0, name: "--window")
        if let unknown = rem1.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: String(
                format: String(
                    localized: "cli.workspace.env.error.unknownFlag",
                    defaultValue: "workspace env: unknown flag '%@'. Known flags: --workspace <id|ref|index>, --window <id|ref|index>, --mask"
                ),
                locale: .current,
                unknown
            ))
        }
        let positionals = rem1.filter { !$0.hasPrefix("--") }
        if positionals.count > 1 || (positionals.count == 1 && workspaceArg != nil) {
            let extra = positionals.count > 1 ? positionals[1] : positionals[0]
            throw CLIError(message: String(
                format: String(
                    localized: "cli.workspace.env.error.extraPositional",
                    defaultValue: "workspace env: unexpected argument '%@'. Expected at most one workspace handle (a positional or --workspace)"
                ),
                locale: .current,
                extra
            ))
        }
        let positional = positionals.first
        let windowRaw = windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride)
        // Match reconnect/disconnect: default to the caller's workspace
        // ($CMUX_WORKSPACE_ID) before the selected one, but only when no explicit
        // --window is given (the caller's workspace may live in another window).
        let target = workspaceArg
            ?? positional
            ?? (windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] : nil)

        var params: [String: Any] = [:]
        let winId = try normalizeWindowHandle(windowRaw, client: client)
        if let winId { params["window_id"] = winId }
        let wsId = try normalizeWorkspaceHandle(target, client: client, windowHandle: winId)
        if let wsId { params["workspace_id"] = wsId }

        let payload = try client.sendV2(method: "workspace.env", params: params)
        let rawEnv = (payload["env"] as? [String: Any]) ?? [:]
        let envStrings: [String: String] = rawEnv.reduce(into: [:]) { result, pair in
            if let value = pair.value as? String { result[pair.key] = value }
        }
        let displayedEnv: [String: String] = mask
            ? envStrings.reduce(into: [String: String]()) { result, pair in
                result[pair.key] = Self.maskedEnvValue(pair.value)
            }
            : envStrings

        if jsonOutput {
            // Format only the envelope's id/ref metadata. The env map is arbitrary
            // user data, so running it through formatIDs (which strips `id` when
            // `ref` is present and `*_id` when a matching `*_ref` exists) could
            // silently drop a user variable; reinsert it verbatim after formatting.
            var envelope = payload
            envelope.removeValue(forKey: "env")
            var formatted = (formatIDs(envelope, mode: idFormat) as? [String: Any]) ?? envelope
            formatted["env"] = displayedEnv
            print(jsonString(formatted))
        } else if envStrings.isEmpty {
            print(String(localized: "cli.workspace.env.empty", defaultValue: "No environment variables"))
        } else {
            for key in envStrings.keys.sorted() {
                print("\(key)=\(displayedEnv[key] ?? "")")
            }
        }
    }

    private func runWorkspaceCloseCommand(
        commandName: String,
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?,
        requireWorkspaceFlag: Bool
    ) throws {
        try rejectUnexpectedArguments(
            commandArgs,
            commandName: commandName,
            valueOptions: ["--workspace", "--window"],
            flags: ["--force"],
            // A positional target is only room for one when --workspace isn't given.
            maxPositionals: requireWorkspaceFlag || optionValue(commandArgs, name: "--workspace") != nil ? 0 : 1
        )
        let target: String?
        if requireWorkspaceFlag {
            guard let workspaceRaw = optionValue(commandArgs, name: "--workspace") else {
                throw CLIError(message: "\(commandName) requires --workspace")
            }
            target = workspaceRaw
        } else {
            let (workspaceArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (_, rem1) = parseOption(rem0, name: "--window")
            target = workspaceArg ?? firstPositionalArgument(rem1, valueOptions: [])
        }

        var params: [String: Any] = [:]
        let force = commandArgs.contains("--force")
        let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride), client: client)
        if let winId { params["window_id"] = winId }
        let wsId = try normalizeWorkspaceHandle(target, client: client, windowHandle: winId)
        if let wsId { params["workspace_id"] = wsId }
        if force { params["force"] = true }
        let payload = try client.sendV2(method: "workspace.close", params: params)
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat, kinds: ["workspace"]))
    }

    private func runWorkspaceSelectCommand(
        commandName: String,
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?,
        requireWorkspaceFlag: Bool
    ) throws {
        try rejectUnexpectedArguments(
            commandArgs,
            commandName: commandName,
            valueOptions: ["--workspace", "--window"],
            // A positional target is only room for one when --workspace isn't given.
            maxPositionals: requireWorkspaceFlag || optionValue(commandArgs, name: "--workspace") != nil ? 0 : 1
        )
        let target: String?
        if requireWorkspaceFlag {
            guard let workspaceRaw = optionValue(commandArgs, name: "--workspace") else {
                throw CLIError(message: "\(commandName) requires --workspace")
            }
            target = workspaceRaw
        } else {
            let (workspaceArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (_, rem1) = parseOption(rem0, name: "--window")
            target = workspaceArg ?? firstPositionalArgument(rem1, valueOptions: [])
        }

        var params: [String: Any] = [:]
        let winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride), client: client)
        if let winId { params["window_id"] = winId }
        let wsId = try normalizeWorkspaceHandle(target, client: client, windowHandle: winId)
        if !requireWorkspaceFlag {
            guard let wsId else {
                throw CLIError(message: "\(commandName): could not resolve workspace handle")
            }
            params["workspace_id"] = wsId
        } else if let wsId {
            params["workspace_id"] = wsId
        }
        let payload = try client.sendV2(method: "workspace.select", params: params)
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat, kinds: ["workspace"]))
    }

    private func runWorkspaceRenameCommand(
        commandName: String,
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?,
        mode: WorkspaceRenameCommandMode
    ) throws {
        let winId: String?
        let wsId: String
        let title: String

        switch mode {
        case .legacy:
            // Every remaining word is the title; `--` lets a title start with a dash.
            try rejectUnexpectedArguments(
                commandArgs,
                commandName: commandName,
                valueOptions: ["--workspace", "--window"],
                maxPositionals: .max
            )
            let (wsArg, rem0) = parseOption(commandArgs, name: "--workspace")
            let (windowOpt, rem1) = parseOption(rem0, name: "--window")
            let windowRaw = windowOpt ?? windowOverride
            let workspaceArg = wsArg ?? (windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] : nil)
            let titleArgs = rem1.dropFirst(rem1.first == "--" ? 1 : 0)
            title = titleArgs.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else {
                throw CLIError(message: "\(commandName) requires a title")
            }
            winId = try normalizeWindowHandle(windowRaw, client: client)
            wsId = try resolveWorkspaceId(workspaceArg, client: client, windowHandle: winId)

        case .namespace:
            try rejectUnexpectedArguments(
                commandArgs,
                commandName: commandName,
                valueOptions: ["--title", "--workspace", "--window"],
                maxPositionals: optionValue(commandArgs, name: "--workspace") == nil ? 1 : 0
            )
            let (titleOpt, rem0) = parseOption(commandArgs, name: "--title")
            let (workspaceArg, rem1) = parseOption(rem0, name: "--workspace")
            let (_, rem2) = parseOption(rem1, name: "--window")
            let positional = firstPositionalArgument(rem2, valueOptions: [])
            let target = workspaceArg ?? positional
            guard let titleOpt else {
                throw CLIError(message: "\(commandName) requires --title <new>")
            }
            title = titleOpt
            winId = try normalizeWindowHandle(windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride), client: client)
            guard let normalizedWorkspaceId = try normalizeWorkspaceHandle(target, client: client, windowHandle: winId) else {
                throw CLIError(message: "\(commandName): could not resolve workspace handle")
            }
            wsId = normalizedWorkspaceId
        }

        var params: [String: Any] = ["title": title, "workspace_id": wsId]
        if let winId { params["window_id"] = winId }
        let payload = try client.sendV2(method: "workspace.rename", params: params)
        printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat, fallbackText: v2OKSummary(payload, idFormat: idFormat, kinds: ["workspace"]))
    }

    /// Top-level `cmux workspace <subcommand>` namespace. Dispatches to the
    /// same v2 socket methods that legacy verbs use (`new-workspace`,
    /// `list-workspaces`, etc.) so behavior matches. Legacy verbs keep working
    /// unchanged for backwards compatibility.
    /// `cmux window default-display [<name>|--clear]` — read/write the shared,
    /// cross-tag default display that DEBUG cmux builds open new windows on.
    ///
    /// Persisted through ``CmuxSettings/JSONConfigStore`` in the shared
    /// `cmux.json` under `app.devWindowDisplay`, so it applies to every tagged
    /// dev build regardless of bundle id. No running app required: the value is
    /// read/written directly on disk via the store on this no-socket early path.
    private func runWindowDefaultDisplayCommand(commandArgs: [String], jsonOutput: Bool) throws {
        let store = JSONConfigStore(fileURL: CmuxConfigLocation().userConfigFile)
        let key = SettingCatalog().app.devWindowDisplay

        // Bridge the actor-backed store to this synchronous CLI: run the async
        // store call on the cooperative pool and block this thread until it
        // signals. The semaphore establishes the happens-before that makes the
        // `nonisolated(unsafe)` result hand-off race-free.
        func runBlocking<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
            let semaphore = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var output: Result<T, Error>!
            Task {
                do { output = .success(try await work()) }
                catch { output = .failure(error) }
                semaphore.signal()
            }
            semaphore.wait()
            return try output.get()
        }

        func currentValue() throws -> String? {
            let trimmed = try runBlocking { await store.value(for: key) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        if commandArgs.contains("--clear") {
            try runBlocking { try await store.reset(key) }
            if jsonOutput { print(jsonString(["default_display": NSNull()])) }
            else { print("Cleared dev window display default.") }
            return
        }

        let positional = commandArgs.filter { !$0.hasPrefix("-") }
        if let raw = positional.first {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw CLIError(message: "window default-display requires a display name, or --clear")
            }
            try runBlocking { try await store.set(name, for: key) }
            if jsonOutput { print(jsonString(["default_display": name])) }
            else { print("Dev builds will open on \"\(name)\" (DEBUG builds, applied at window creation).") }
            return
        }

        let current = try currentValue()
        if jsonOutput {
            if let current {
                print(jsonString(["default_display": current]))
            } else {
                print(jsonString(["default_display": NSNull()]))
            }
        } else {
            print(current ?? "(unset)")
        }
    }

    private func runWindowNamespace(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        guard let sub = commandArgs.first?.lowercased() else {
            throw CLIError(message: "window requires a subcommand. Try: display, displays, default-display")
        }
        let rest = Array(commandArgs.dropFirst())
        switch sub {
        case "displays":
            try rejectUnexpectedArguments(rest, commandName: "window displays", valueOptions: [], maxPositionals: 0)
            try runWindowDisplaysCommand(client: client, jsonOutput: jsonOutput)
        case "display":
            try runWindowDisplayCommand(
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride
            )
        default:
            throw CLIError(message: "Unknown window subcommand: \(sub). Try: display, displays")
        }
    }

    /// `cmux canvas <info|mode|set-frame|align|reveal|overview|set-viewport|new-pane|…>`
    /// — workspace canvas-layout control over the v2 `canvas.*` methods.
    private func runCanvasNamespace(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        guard let sub = commandArgs.first?.lowercased() else {
            throw CLIError(message: "canvas requires a subcommand. Try: info, mode, set-frame, align, reveal, overview, zoom, set-viewport, new-pane")
        }
        let rest = Array(commandArgs.dropFirst())
        if let rules = canvasArgumentRules(sub: sub, args: rest) {
            let valueOptions = rules.valueOptions.union(["--workspace"])
            try rejectUnexpectedArguments(
                rest,
                commandName: "canvas \(sub)",
                valueOptions: valueOptions,
                maxPositionals: rules.maxPositionals
            )
            // A blank handle resolves to nothing and would fall back to the
            // selected workspace or focused surface, so it counts as missing.
            // Check every occurrence: a repeated option is read by its first
            // value, and a blank later one must not pass unnoticed.
            var scanIndex = 0
            while scanIndex < rest.count, rest[scanIndex] != "--" {
                let arg = rest[scanIndex]
                var option = arg
                var value: String?
                if let equals = arg.firstIndex(of: "="), valueOptions.contains(String(arg[..<equals])) {
                    option = String(arg[..<equals])
                    value = String(arg[arg.index(after: equals)...])
                    scanIndex += 1
                } else if valueOptions.contains(arg) {
                    value = rest[scanIndex + 1]
                    scanIndex += 2
                } else {
                    scanIndex += 1
                }
                if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw missingOptionValueError(option, commandName: "canvas \(sub)")
                }
            }
        }
        // Split flags ("--name value" or "--name=value") from bare positionals
        // so a flag's value is never mistaken for a positional argument.
        // Every canvas flag takes a value; after `--` everything is positional.
        var positionals: [String] = []
        var index = 0
        var pastTerminator = false
        while index < rest.count {
            let arg = rest[index]
            if pastTerminator {
                positionals.append(arg)
                index += 1
            } else if arg == "--" {
                pastTerminator = true
                index += 1
            } else if arg.hasPrefix("--") {
                index += arg.contains("=") ? 1 : 2
            } else {
                positionals.append(arg)
                index += 1
            }
        }

        var params: [String: Any] = [:]
        if let workspaceRaw = optionValue(rest, name: "--workspace"),
           let wsId = try normalizeWorkspaceHandle(workspaceRaw, client: client) {
            params["workspace_id"] = wsId
        }

        func surfaceParam(positional: String?, required: Bool) throws {
            let raw = optionValue(rest, name: "--surface") ?? positional
            if let raw, let surfaceId = try normalizeSurfaceHandle(raw, client: client) {
                params["surface_id"] = surfaceId
            } else if required {
                throw CLIError(message: "canvas \(sub) requires a surface (positional or --surface <id|ref>)")
            }
        }

        let method: String
        switch sub {
        case "info":
            method = "canvas.info"
        case "mode":
            guard let mode = positionals.first?.lowercased(),
                  ["canvas", "splits", "toggle"].contains(mode) else {
                throw CLIError(message: "Usage: cmux canvas mode <canvas|splits|toggle>")
            }
            params["mode"] = mode
            method = "canvas.set_mode"
        case "set-frame":
            try surfaceParam(positional: positionals.first, required: true)
            for key in ["x", "y", "width", "height"] {
                guard let raw = optionValue(rest, name: "--\(key)"), let value = Double(raw) else {
                    throw CLIError(message: "canvas set-frame requires numeric --x --y --width --height")
                }
                params[key] = value
            }
            method = "canvas.set_frame"
        case "align":
            guard let command = positionals.first?.lowercased() else {
                throw CLIError(message: "Usage: cmux canvas align <tidy|align-left|align-right|align-top|align-bottom|equalize-widths|equalize-heights|distribute-horizontally|distribute-vertically>")
            }
            params["command"] = command
            method = "canvas.align"
        case "reveal":
            try surfaceParam(positional: positionals.first, required: false)
            method = "canvas.reveal"
        case "overview":
            method = "canvas.overview"
        case "zoom":
            guard let direction = positionals.first?.lowercased(),
                  ["in", "out", "reset"].contains(direction) else {
                throw CLIError(message: "Usage: cmux canvas zoom <in|out|reset>")
            }
            params["direction"] = direction
            method = "canvas.zoom"
        case "join":
            try surfaceParam(positional: positionals.first, required: true)
            guard let targetRaw = positionals.dropFirst().first ?? optionValue(rest, name: "--target"),
                  let targetId = try normalizeSurfaceHandle(targetRaw, client: client) else {
                throw CLIError(message: "Usage: cmux canvas join <surface> <target-surface>")
            }
            params["target_surface_id"] = targetId
            method = "canvas.join"
        case "break":
            try surfaceParam(positional: positionals.first, required: true)
            method = "canvas.break"
        case "select-tab":
            try surfaceParam(positional: positionals.first, required: true)
            method = "canvas.select_tab"
        case "set-viewport":
            for key in ["x", "y"] {
                guard let raw = optionValue(rest, name: "--\(key)"), let value = Double(raw) else {
                    throw CLIError(message: "canvas set-viewport requires numeric --x --y")
                }
                params[key] = value
            }
            if let raw = optionValue(rest, name: "--zoom") {
                guard let value = Double(raw) else {
                    throw CLIError(message: "canvas set-viewport --zoom must be numeric")
                }
                params["zoom"] = value
            }
            method = "canvas.set_viewport"
        case "new-pane":
            if let type = optionValue(rest, name: "--type")?.lowercased() {
                guard ["terminal", "browser", "simulator", "chief"].contains(type) else {
                    throw CLIError(message: String(localized: "cli.canvas.error.newPaneTypeUsage", defaultValue: "Usage: cmux canvas new-pane [--type terminal|browser|simulator|chief]"))
                }
                params["type"] = type
            }
            method = "canvas.new_pane"
        default:
            throw CLIError(message: "Unknown canvas subcommand: \(sub). Try: info, mode, set-frame, align, reveal, overview, zoom, join, break, select-tab, set-viewport, new-pane")
        }

        let payload = try client.sendV2(method: method, params: params)
        printV2Payload(
            payload,
            jsonOutput: jsonOutput,
            idFormat: idFormat,
            fallbackText: v2OKSummary(payload, idFormat: idFormat, kinds: ["workspace", "surface"])
        )
    }

    /// The options a `canvas` subcommand reads a value for besides
    /// `--workspace`, and how many positionals it takes once `--surface` or
    /// `--target` fill their part. `nil` for an unknown subcommand.
    private func canvasArgumentRules(
        sub: String,
        args: [String]
    ) -> (valueOptions: Set<String>, maxPositionals: Int)? {
        func given(_ name: String) -> Bool { optionValue(args, name: name) != nil }
        let surfaceSlot = given("--surface") ? 0 : 1
        switch sub {
        case "info", "overview":
            return ([], 0)
        case "mode", "align", "zoom":
            return ([], 1)
        case "set-frame":
            return (["--surface", "--x", "--y", "--width", "--height"], surfaceSlot)
        case "reveal", "break", "select-tab":
            return (["--surface"], surfaceSlot)
        case "join":
            // `join <surface> <target>`, `join <surface> --target <t>`, or both as options.
            return (["--surface", "--target"], given("--surface") ? 0 : (given("--target") ? 1 : 2))
        case "set-viewport":
            return (["--x", "--y", "--zoom"], 0)
        case "new-pane":
            return (["--type"], 0)
        default:
            return nil
        }
    }

    /// `cmux window displays` — list connected displays (name + index).
    private func runWindowDisplaysCommand(client: SocketClient, jsonOutput: Bool) throws {
        let response = try client.sendV2(method: "window.displays")
        if jsonOutput {
            print(jsonString(response))
            return
        }
        let displays = (response["displays"] as? [[String: Any]]) ?? []
        if displays.isEmpty {
            print("No displays found.")
            return
        }
        for display in displays {
            let name = (display["name"] as? String) ?? "(unknown)"
            let index = (display["index"] as? Int) ?? -1
            let isMain = (display["main"] as? Bool) ?? false
            print("\(index): \(name)\(isMain ? "  (main)" : "")")
        }
    }

    /// `cmux window display "<name>"` — move this instance's window(s) onto the
    /// named display, preserving size. `--list` is an alias for `window displays`.
    private func runWindowDisplayCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        // Strip --window and its value first, so a value like `-l` isn't read as the list flag.
        let (_, withoutWindow) = parseOption(commandArgs, name: "--window")
        let optionTerminator = withoutWindow.firstIndex(of: "--") ?? withoutWindow.endIndex
        let lists = withoutWindow[..<optionTerminator].contains { $0 == "--list" || $0 == "-l" }
        // One display name (quote a name with spaces), or none when listing.
        try rejectUnexpectedArguments(
            commandArgs,
            commandName: "window display",
            valueOptions: ["--window"],
            flags: ["--list", "-l"],
            maxPositionals: lists ? 0 : 1
        )
        if lists {
            try runWindowDisplaysCommand(client: client, jsonOutput: jsonOutput)
            return
        }
        guard let displayName = firstPositionalArgument(withoutWindow, valueOptions: []), !displayName.isEmpty else {
            throw CLIError(message: "window display requires a display name. Usage: cmux window display \"LG HDR 4K\"  (list names with: cmux window displays)")
        }
        var params: [String: Any] = ["display": displayName]
        // --window works after the subcommand too; dropping it would move every main window.
        if let windowRaw = windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride) {
            guard let normalized = try normalizeWindowHandle(windowRaw, client: client) else {
                // An empty --window would otherwise be sent as an empty window id.
                throw missingOptionValueError("--window", commandName: "window display")
            }
            params["window_id"] = normalized
        }
        let response = try client.sendV2(method: "window.display", params: params)
        if jsonOutput {
            print(jsonString(formatIDs(response, mode: idFormat)))
            return
        }
        let resolvedDisplay = (response["display"] as? String) ?? displayName
        let movedCount = (response["moved"] as? [Any])?.count ?? 0
        print("Moved \(movedCount) window\(movedCount == 1 ? "" : "s") to \(resolvedDisplay).")
    }

    private func runWorkspaceNamespace(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        preserveStableListIDs: Bool,
        windowOverride: String?
    ) throws {
        guard let sub = commandArgs.first?.lowercased() else {
            throw CLIError(message: String(
                localized: "cli.error.workspaceSubcommandRequired",
                defaultValue: "workspace requires a subcommand. Try: list, create, env, close, rename, select, status, reconnect, disconnect, loading, group"
            ))
        }
        let rest = Array(commandArgs.dropFirst())
        switch sub {
        case "group":
            try runWorkspaceGroup(
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride
            )
        case "list":
            try runWorkspaceListCommand(
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                preserveStableIDs: preserveStableListIDs,
                windowOverride: windowOverride
            )
        case "create":
            try runWorkspaceCreateCommand(
                commandName: "workspace create",
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride,
                honorJSONOutput: true
            )
        case "env":
            try runWorkspaceEnvCommand(
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride
            )
        case "close":
            try runWorkspaceCloseCommand(
                commandName: "workspace close",
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride,
                requireWorkspaceFlag: false
            )
        case "rename":
            try runWorkspaceRenameCommand(
                commandName: "workspace rename",
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride,
                mode: .namespace
            )
        case "status":
            throw CLIError(message: "workspace status is disabled in cmuxlite")
        case "select":
            try runWorkspaceSelectCommand(
                commandName: "workspace select",
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride,
                requireWorkspaceFlag: false
            )
        case "reconnect":
            try runWorkspaceRemoteConnectionCommand(
                commandName: "workspace reconnect",
                method: "workspace.remote.reconnect",
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride
            )
        case "disconnect":
            try runWorkspaceRemoteConnectionCommand(
                commandName: "workspace disconnect",
                method: "workspace.remote.disconnect",
                commandArgs: rest,
                client: client,
                jsonOutput: jsonOutput,
                idFormat: idFormat,
                windowOverride: windowOverride
            )
        case "loading":
            try runWorkspaceLoading(commandArgs: rest, client: client, windowId: windowOverride, jsonOutput: jsonOutput)
        default:
            throw CLIError(message: String(
                format: String(
                    localized: "cli.error.workspaceSubcommandUnknown",
                    defaultValue: "Unknown workspace subcommand: %@. Try: list, create, env, close, rename, select, status, reconnect, disconnect, loading, group"
                ),
                locale: .current,
                sub
            ))
        }
    }

    /// `cmux workspace reconnect|disconnect` — manual control over a remote
    /// (SSH) workspace's connection. Targets the positional/`--workspace`
    /// handle, then the caller's workspace, then the selected workspace.
    private func runWorkspaceRemoteConnectionCommand(
        commandName: String,
        method: String,
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        try rejectUnexpectedArguments(
            commandArgs,
            commandName: commandName,
            valueOptions: ["--workspace", "--window"],
            maxPositionals: optionValue(commandArgs, name: "--workspace") == nil ? 1 : 0
        )
        let (workspaceArg, rem0) = parseOption(commandArgs, name: "--workspace")
        let (_, rem1) = parseOption(rem0, name: "--window")
        let positional = firstPositionalArgument(rem1, valueOptions: [])
        let windowRaw = windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride)
        // With an explicit --window and no workspace argument, target that
        // window's selected workspace on the server instead of the caller's
        // CMUX_WORKSPACE_ID, which may live in a different window.
        let target = workspaceArg
            ?? positional
            ?? (windowRaw == nil ? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] : nil)

        var params: [String: Any] = [:]
        let winId = try normalizeWindowHandle(windowRaw, client: client)
        if let winId { params["window_id"] = winId }
        if let wsId = try normalizeWorkspaceHandle(target, client: client, windowHandle: winId) {
            params["workspace_id"] = wsId
        }
        let payload = try client.sendV2(method: method, params: params)
        printV2Payload(
            payload,
            jsonOutput: jsonOutput,
            idFormat: idFormat,
            fallbackText: v2OKSummary(payload, idFormat: idFormat, kinds: ["workspace", "window"])
        )
    }

    /// Emit a workspace-group mutation response, including removal impact.
    private func printWorkspaceGroupResponse(
        _ response: [String: Any],
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) {
        if jsonOutput {
            print(jsonString(formatIDs(response, mode: idFormat)))
        } else if response["operation"] as? String == "dissolved",
                  let count = (response["kept_workspace_count"] as? NSNumber)?.intValue {
            let format = count == 1
                ? String(localized: "cli.workspaceGroup.response.dissolved.one", defaultValue: "OK group dissolved (kept %lld workspace)")
                : String(localized: "cli.workspaceGroup.response.dissolved.other", defaultValue: "OK group dissolved (kept %lld workspaces)")
            print(String.localizedStringWithFormat(format, Int64(count)))
        } else if response["operation"] as? String == "closed_workspaces",
                  let count = (response["closed_workspace_count"] as? NSNumber)?.intValue {
            let format = count == 1
                ? String(localized: "cli.workspaceGroup.response.closed.one", defaultValue: "OK group deleted (closed %lld workspace)")
                : String(localized: "cli.workspaceGroup.response.closed.other", defaultValue: "OK group deleted (closed %lld workspaces)")
            print(String.localizedStringWithFormat(format, Int64(count)))
        } else {
            print("OK")
        }
    }

    /// Print a one-time deprecation hint to stderr for a legacy CLI verb that
    /// has a `cmux workspace <subcommand>` replacement. Honors CMUX_QUIET so
    /// scripts can opt out.
    private static let cliDeprecationNoticeShownKey = "CMUX_CLI_DEPRECATION_SHOWN"
    static func warnLegacyVerbDeprecated(_ legacy: String, replacement: String) {
        if ProcessInfo.processInfo.environment["CMUX_QUIET"] != nil { return }
        if getenv(cliDeprecationNoticeShownKey) != nil { return }
        cliWriteStderr("cmux: '\(legacy)' is now an alias for '\(replacement)'. The legacy form keeps working indefinitely; set CMUX_QUIET=1 to silence this notice.\n")
        setenv(cliDeprecationNoticeShownKey, "1", 1)
    }

    private func runWorkspaceGroup(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        guard let sub = commandArgs.first?.lowercased() else {
            throw CLIError(message: "workspace-group requires a subcommand. Try: list, create, ungroup, delete, rename, collapse, expand, pin, unpin, add, remove, set-anchor, new-workspace, set-color, set-icon, move, focus")
        }
        let rest = Array(commandArgs.dropFirst())
        if let rules = workspaceGroupArgumentRules(sub: sub, args: rest) {
            // `delete` keeps ignoring what follows `--`, which
            // CLIWorkspaceGroupSafetyTests pins: a token there is not an option,
            // so it cannot ask for the workspaces to be closed.
            let terminator = rest.firstIndex(of: "--")
            var checked = sub == "delete" ? Array(rest[..<(terminator ?? rest.endIndex)]) : rest
            // `set-color --hex=` and `set-icon --symbol=` still clear, as they
            // did before these checks: an attached empty value is allowed here.
            if sub == "set-color" || sub == "set-icon" {
                let clearTokens: Set<String> = ["--hex=", "--color=", "--symbol=", "--icon="]
                let end = checked.firstIndex(of: "--") ?? checked.endIndex
                checked = checked[..<end].filter { !clearTokens.contains($0) } + checked[end...]
            }
            try rejectUnexpectedArguments(
                checked,
                commandName: "workspace group \(sub)",
                valueOptions: rules.valueOptions,
                flags: rules.flags,
                maxPositionals: rules.maxPositionals
            )
            // The handlers skip a bare `-` when they look for a positional, so
            // it would be dropped without a word. After `--`, or as an option's
            // value, it is literal.
            var index = 0
            while index < (terminator ?? rest.endIndex) {
                if rules.valueOptions.contains(rest[index]) {
                    index += 2
                    continue
                }
                if rest[index] == "-" {
                    throw CLIError(message: String.localizedStringWithFormat(
                        String(localized: "cli.arguments.error.unexpectedArgument", defaultValue: "%1$@: unexpected argument %2$@"),
                        "workspace group \(sub)",
                        rest[index]
                    ))
                }
                index += 1
            }
            // An unset `--window "$VAR"` must fail instead of falling back to
            // the caller's window.
            if let windowRaw = optionValue(rest, name: "--window"),
               windowRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw CLIError(message: String(
                    localized: "cli.window.error.handleBlank",
                    defaultValue: "Window handle is blank"
                ))
            }
        }
        var params: [String: Any] = [:]
        try applyWindowOrCallerContext(to: &params, client: client, windowRaw: windowFromArgsOrOverride(rest, windowOverride: windowOverride))

        func resolveGroupId(in rest: [String]) throws -> String {
            let (gidOpt, rem0) = parseOption(rest, name: "--group")
            if let gidOpt { return gidOpt }
            // Strip --window before scanning for a positional so a `--window
            // <value>` pair never gets parsed as the group id. After `--` the
            // group id is taken literally.
            let (_, rem1) = parseOption(rem0, name: "--window")
            if let positional = firstPositionalArgument(rem1, valueOptions: []) {
                return positional
            }
            throw CLIError(message: "workspace-group \(sub) requires a group id or --group <id>")
        }

        switch sub {
        case "list":
            let payload = try client.sendV2(method: "workspace.group.list", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(payload, mode: idFormat)))
            } else {
                let groups = payload["groups"] as? [[String: Any]] ?? []
                if groups.isEmpty {
                    print("No groups")
                } else {
                    for g in groups {
                        let handle = textHandle(g, idFormat: idFormat)
                        let name = (g["name"] as? String) ?? ""
                        let count = (g["member_count"] as? Int) ?? 0
                        let pin = (g["is_pinned"] as? Bool) == true ? " [pinned]" : ""
                        let coll = (g["is_collapsed"] as? Bool) == true ? " [collapsed]" : ""
                        print("\(handle)  \(name)  (\(count) members)\(pin)\(coll)")
                    }
                }
            }

        case "create":
            let (nameOpt, rem0) = parseOption(rest, name: "--name")
            let (cwdOpt, rem1) = parseOption(rem0, name: "--cwd")
            let (fromOpt, rem2) = parseOption(rem1, name: "--from")
            let (idempotencyOpt, rem3) = parseOption(rem2, name: "--idempotency-key")
            let (externalIDOpt, rem4) = parseOption(rem3, name: "--external-id")
            let (_, rem5) = parseOption(rem4, name: "--window")
            // Use the remainder AFTER every named option is stripped so the
            // positional name lookup can't pick up --from/--window values.
            let resolvedName = nameOpt ?? firstPositionalArgument(rem5, valueOptions: []) ?? ""
            params["name"] = resolvedName
            if let cwdOpt { params["cwd"] = resolvePath(cwdOpt) }
            if let idempotencyOpt { params["idempotency_key"] = idempotencyOpt }
            if let externalIDOpt { params["external_id"] = externalIDOpt }
            let ids = fromOpt?.split(separator: ",").map {
                String($0).trimmingCharacters(in: .whitespaces)
            } ?? []
            params["child_workspace_ids"] = ids
            let response = try client.sendV2(method: "workspace.group.create", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(response, mode: idFormat)))
            } else if let group = response["group"] as? [String: Any] {
                print("OK \(textHandle(group, idFormat: idFormat))")
            } else {
                print("OK")
            }

        case "ungroup":
            let optionTerminator = rest.firstIndex(of: "--") ?? rest.endIndex
            let removeAnchor = rest[..<optionTerminator].contains("--remove-generated-anchor")
            let routedArgs = rest.enumerated().compactMap { index, argument in
                index < optionTerminator && argument == "--remove-generated-anchor" ? nil : argument
            }
            params["group_id"] = try resolveGroupId(in: routedArgs)
            if removeAnchor { params["remove_generated_anchor"] = true }
            let resp = try client.sendV2(method: "workspace.group.ungroup", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "delete":
            let optionTerminator = rest.firstIndex(of: "--") ?? rest.endIndex
            let closesWorkspaces = rest[..<optionTerminator].contains("--close-workspaces")
            let routedArgs = rest.enumerated().compactMap { index, argument in
                index < optionTerminator && (argument == "--close-workspaces" || argument == "--remove-generated-anchor") ? nil : argument
            }
            params["group_id"] = try resolveGroupId(in: routedArgs)
            let method = closesWorkspaces ? "workspace.group.delete" : "workspace.group.ungroup"
            if closesWorkspaces { params["close_workspaces"] = true }
            if rest[..<optionTerminator].contains("--remove-generated-anchor") {
                params["remove_generated_anchor"] = true
            }
            let resp = try client.sendV2(method: method, params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "rename":
            let (nameOpt, rem0) = parseOption(rest, name: "--name")
            let (groupOpt, rem1) = parseOption(rem0, name: "--group")
            // Strip --window too, so its value is never read as the new name.
            let (_, rem2) = parseOption(rem1, name: "--window")
            var positionals: [String] = []
            var pastTerminator = false
            for argument in rem2 {
                if !pastTerminator, argument == "--" {
                    pastTerminator = true
                } else if pastTerminator || !argument.hasPrefix("-") {
                    positionals.append(argument)
                }
            }
            guard let gid = groupOpt ?? positionals.first else {
                throw CLIError(message: "workspace-group rename requires a group id or --group <id>")
            }
            params["group_id"] = gid
            guard let newName = nameOpt ?? positionals.dropFirst(groupOpt == nil ? 1 : 0).first else {
                throw CLIError(message: "rename requires --name <name>")
            }
            params["name"] = newName
            let resp = try client.sendV2(method: "workspace.group.rename", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "collapse", "expand":
            params["group_id"] = try resolveGroupId(in: rest)
            let resp = try client.sendV2(method: "workspace.group.\(sub)", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "pin", "unpin":
            params["group_id"] = try resolveGroupId(in: rest)
            let resp = try client.sendV2(method: "workspace.group.\(sub)", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "add":
            let (groupOpt, rem0) = parseOption(rest, name: "--group")
            let (wsOpt, _) = parseOption(rem0, name: "--workspace")
            guard let gid = groupOpt, let wsId = wsOpt else {
                throw CLIError(message: "add requires --group <id> --workspace <id>")
            }
            params["group_id"] = gid
            params["workspace_id"] = wsId
            let resp = try client.sendV2(method: "workspace.group.add", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "remove":
            let (wsOpt, rem0) = parseOption(rest, name: "--workspace")
            // Strip --window before scanning for a positional so a `--window
            // <value>` pair never gets parsed as the workspace id.
            let (_, rem1) = parseOption(rem0, name: "--window")
            guard let wsId = wsOpt ?? firstPositionalArgument(rem1, valueOptions: []) else {
                throw CLIError(message: "remove requires --workspace <id>")
            }
            params["workspace_id"] = wsId
            let resp = try client.sendV2(method: "workspace.group.remove", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "set-anchor":
            let (groupOpt, rem0) = parseOption(rest, name: "--group")
            let (wsOpt, _) = parseOption(rem0, name: "--workspace")
            guard let gid = groupOpt, let wsId = wsOpt else {
                throw CLIError(message: "set-anchor requires --group <id> --workspace <id>")
            }
            params["group_id"] = gid
            params["workspace_id"] = wsId
            let resp = try client.sendV2(method: "workspace.group.set_anchor", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "new-workspace":
            let (placementOpt, rem0) = parseOption(rest, name: "--placement")
            params["group_id"] = try resolveGroupId(in: rem0)
            if let placementOpt {
                params["placement"] = placementOpt
            }
            let response = try client.sendV2(method: "workspace.group.new_workspace", params: params)
            if jsonOutput {
                print(jsonString(formatIDs(response, mode: idFormat)))
            } else if let wsId = response["workspace_ref"] as? String {
                print("OK \(wsId)")
            } else {
                print("OK")
            }

        case "set-color":
            let (hexOpt, rem1) = parseOption(rest, name: "--hex")
            // --color is an alias for --hex (mirrors the `custom_color`
            // response field the RPC accepts under the `color` key).
            // Always consume --color so it cannot be mistaken for the group id
            // when both flags are passed; --hex wins.
            let (colorOpt, rem0) = parseOption(rem1, name: "--color")
            params["group_id"] = try resolveGroupId(in: rem0)
            // Leaving out --hex/--color, or passing `""`, clears the color.
            params["hex"] = hexOpt ?? colorOpt ?? ""
            let resp = try client.sendV2(method: "workspace.group.set_color", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "set-icon":
            let (symbolOpt, rem1) = parseOption(rest, name: "--symbol")
            // --icon is an alias for --symbol (mirrors the `icon_symbol`
            // response field the RPC accepts under the `icon` key).
            // Always consume --icon so it cannot be mistaken for the group id
            // when both flags are passed; --symbol wins.
            let (iconOpt, rem0) = parseOption(rem1, name: "--icon")
            params["group_id"] = try resolveGroupId(in: rem0)
            params["symbol"] = symbolOpt ?? iconOpt ?? ""
            let resp = try client.sendV2(method: "workspace.group.set_icon", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "move":
            let (toIndexOpt, rem0) = parseOption(rest, name: "--to-index")
            let (beforeOpt, rem1) = parseOption(rem0, name: "--before")
            let (afterOpt, rem2) = parseOption(rem1, name: "--after")
            // Resolve the source group from rem2, which has every
            // move-position flag stripped — otherwise the positional scan
            // could pick up the value of --to-index/--before/--after.
            params["group_id"] = try resolveGroupId(in: rem2)
            if let toIndexOpt {
                guard let n = Int(toIndexOpt) else {
                    throw CLIError(message: "move --to-index must be an integer")
                }
                params["to_index"] = n
            } else if let beforeOpt {
                params["before_group_id"] = beforeOpt
            } else if let afterOpt {
                params["after_group_id"] = afterOpt
            } else {
                throw CLIError(message: "move requires --to-index <n>, --before <group>, or --after <group>")
            }
            let resp = try client.sendV2(method: "workspace.group.move", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        case "focus":
            params["group_id"] = try resolveGroupId(in: rest)
            let resp = try client.sendV2(method: "workspace.group.focus", params: params)
            printWorkspaceGroupResponse(resp, jsonOutput: jsonOutput, idFormat: idFormat)

        default:
            throw CLIError(message: "Unknown workspace-group subcommand: \(sub)")
        }
    }

    /// The options each `workspace group` subcommand reads a value for, the
    /// flags it takes, and how many positionals are left once named options
    /// fill their part (a `--group` replaces the positional group id).
    /// `list` and unknown subcommands aren't checked here.
    private func workspaceGroupArgumentRules(
        sub: String,
        args: [String]
    ) -> (valueOptions: Set<String>, flags: Set<String>, maxPositionals: Int)? {
        func given(_ name: String) -> Bool { optionValue(args, name: name) != nil }
        let groupSlot = given("--group") ? 0 : 1
        switch sub {
        case "create":
            return (["--name", "--cwd", "--from", "--idempotency-key", "--external-id", "--window"], [], given("--name") ? 0 : 1)
        case "ungroup":
            return (["--group", "--window"], ["--remove-generated-anchor"], groupSlot)
        case "delete":
            return (["--group", "--window"], ["--close-workspaces", "--remove-generated-anchor"], groupSlot)
        case "rename":
            return (["--name", "--group", "--window"], [], groupSlot + (given("--name") ? 0 : 1))
        case "collapse", "expand", "pin", "unpin", "focus":
            return (["--group", "--window"], [], groupSlot)
        case "add", "set-anchor":
            return (["--group", "--workspace", "--window"], [], 0)
        case "remove":
            return (["--workspace", "--window"], [], given("--workspace") ? 0 : 1)
        case "new-workspace":
            return (["--placement", "--group", "--window"], [], groupSlot)
        case "set-color":
            return (["--hex", "--color", "--group", "--window"], [], groupSlot)
        case "set-icon":
            return (["--symbol", "--icon", "--group", "--window"], [], groupSlot)
        case "move":
            return (["--to-index", "--before", "--after", "--group", "--window"], [], groupSlot)
        default:
            return nil
        }
    }

    private func runRenameTab(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?
    ) throws {
        let (workspaceOpt, rem0) = parseOption(commandArgs, name: "--workspace")
        let (tabOpt, rem1) = parseOption(rem0, name: "--tab")
        let (surfaceOpt, rem2) = parseOption(rem1, name: "--surface")
        let (titleOpt, rem3) = parseOption(rem2, name: "--title")
        let (windowOpt, rem4) = parseOption(rem3, name: "--window")

        if rem4.contains("--action") {
            throw CLIError(message: "rename-tab does not accept --action (it always performs rename)")
        }
        if let unknown = rem4.first(where: { $0.hasPrefix("--") && $0 != "--" }) {
            throw CLIError(message: "rename-tab: unknown flag '\(unknown)'")
        }

        let inferredTitle = rem4
            .dropFirst(rem4.first == "--" ? 1 : 0)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (titleOpt ?? (inferredTitle.isEmpty ? nil : inferredTitle))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let title, !title.isEmpty else {
            throw CLIError(message: "rename-tab requires a title")
        }

        var forwarded: [String] = ["--action", "rename", "--title", title]
        if let workspaceOpt {
            forwarded += ["--workspace", workspaceOpt]
        }
        if let tabOpt {
            forwarded += ["--tab", tabOpt]
        } else if let surfaceOpt {
            forwarded += ["--surface", surfaceOpt]
        }
        if let windowOpt {
            forwarded += ["--window", windowOpt]
        }

        try runTabAction(
            commandArgs: forwarded,
            client: client,
            jsonOutput: jsonOutput,
            idFormat: idFormat,
            windowOverride: windowOverride
        )
    }
    private struct VMPtyWebSocketEndpoint {
        let url: String
        let headers: [String: String]
        let token: String
        let sessionId: String
        let attachmentId: String
        let expiresAtUnix: Int64
        let daemon: VMDaemonWebSocketEndpoint?
    }

    struct VMDaemonWebSocketEndpoint {
        let url: String
        let headers: [String: String]
        let token: String
        let sessionId: String
        let expiresAtUnix: Int64
    }

    private struct VMPtyWebSocketConfig: Codable {
        let url: String
        let headers: [String: String]
        let token: String
        let sessionId: String
        let attachmentId: String
    }

    private struct TerminalSize {
        let cols: Int
        let rows: Int
    }

    private struct RemoteDaemonManifest: Decodable {
        struct Entry: Decodable {
            let goOS: String
            let goArch: String
            let assetName: String
            let downloadURL: String
            let sha256: String
        }

        let schemaVersion: Int
        let appVersion: String
        let releaseTag: String
        let releaseURL: String
        let checksumsAssetName: String
        let checksumsURL: String
        let entries: [Entry]

        func entry(goOS: String, goArch: String) -> Entry? {
            entries.first { $0.goOS == goOS && $0.goArch == goArch }
        }
    }

    private func generateRemoteRelayPort() -> Int {
        // Random port in the ephemeral range (49152-65535)
        Int.random(in: 49152...65535)
    }

    private func randomHex(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw CLIError(message: "failed to generate SSH relay credential")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func runSSH(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String?,
        defaultTerminalTransport: WorkspaceRemoteTerminalTransport = .ssh,
        terminalProfile: WorkspaceRemoteTerminalProfile = .shell
    ) throws {
        // Use the socket path from this invocation (supports --socket overrides).
        let localSocketPath = client.socketPath
        let remoteRelayPort = generateRemoteRelayPort()
        let relayID = UUID().uuidString.lowercased()
        let relayToken = try randomHex(byteCount: 32)
        let sshOptions = try parseSSHCommandOptions(
            commandArgs,
            localSocketPath: localSocketPath,
            remoteRelayPort: remoteRelayPort,
            windowOverride: windowOverride,
            defaultTerminalTransport: defaultTerminalTransport,
            terminalProfile: terminalProfile
        )
        try runSSHWithOptions(
            sshOptions,
            relayID: relayID,
            relayToken: relayToken,
            client: client,
            jsonOutput: jsonOutput,
            idFormat: idFormat
        )
    }

    /// Mirrors a remote host's tmux sessions; interactive SSH authentication runs
    /// inline in the caller's terminal before retrying over the shared master.
    private func runRemoteTmux(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool
    ) throws {
        let invocation = try RemoteTmuxInvocation.parse(
            commandArgs,
            localizationBundle: CLIExecutableLocator.enclosingAppBundle() ?? .main
        )
        if case .list = invocation.action {
            try runRemoteTmuxList(invocation: invocation, client: client, jsonOutput: jsonOutput)
            return
        }
        let destination = invocation.destination
        let port = invocation.port
        let identityFile = invocation.identityFile
        let workspaceName = invocation.workspaceName
        let focus = invocation.focus
        let newWindow = invocation.newWindow
        let transport = invocation.transport
        let transportPort = invocation.transportPort
        let transportHelperPath = invocation.transportHelperPath
        let broker = invocation.broker

        var params: [String: Any] = ["host": destination]
        if let port { params["port"] = port }
        if let identityFile, !identityFile.isEmpty { params["identity_file"] = identityFile }
        if let trimmedWorkspaceName = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedWorkspaceName.isEmpty {
            params["workspace_name"] = trimmedWorkspaceName
        }
        if let transport { params["transport"] = transport }
        if let transportPort { params["transport_port"] = transportPort }
        if let transportHelperPath { params["transport_helper_path"] = transportHelperPath }
        if let broker { params["transport_broker"] = broker }
        if let socketName = invocation.socketName { params["socket_name"] = socketName }
        params["activate"] = focus ?? Self.defaultFocusForUserOpen()
        if case let .attach(session) = invocation.action {
            params["session"] = session
        }
        if !newWindow {
            try applyWindowOrCallerContext(to: &params, client: client, windowRaw: nil)
        }
        // A login can take a while, and cmux waits for it as long as the connection is still
        // working, so say that the wait is deliberate and how to end it.
        if !jsonOutput {
            print("Connecting to \(destination)… (waits while the login is in progress; Ctrl-C to stop)")
        }

        // Retry interactive authentication once; never spin on auth-required.
        let method = newWindow ? "remote.tmux.window" : "remote.tmux.mirror"
        var didAuthenticate = false
        while true {
            let progress = jsonOutput
                ? nil : RemoteTmuxAttachProgressReporter(socketPath: client.socketPath, params: params)
            progress?.start()
            let result: [String: Any]
            do {
                result = try client.sendV2(
                    method: method,
                    params: params,
                    // Attach owns its inactivity deadline; ongoing login output
                    // may legitimately keep it active without a wall-clock cap.
                    waitUntilCompletion: true
                )
            } catch {
                progress?.stop()
                throw error
            }
            progress?.stop()
            if (result["mirrored"] as? Bool) == true {
                if jsonOutput {
                    print(jsonString(result))
                } else {
                    let windowId = (result["window_id"] as? String) ?? ""
                    let count = (result["workspace_ids"] as? [Any])?.count ?? 0
                    print("OK host=\(destination) workspaces=\(count) window=\(windowId)")
                }
                return
            }
            if (result["auth_required"] as? Bool) == true {
                guard !didAuthenticate else {
                    throw CLIError(
                        message: "ssh-tmux: authentication did not open the connection to \(destination)"
                    )
                }
                guard let sshArgv = result["ssh_argv"] as? [String], !sshArgv.isEmpty else {
                    throw CLIError(
                        message: "ssh-tmux: cmux did not return an ssh command for authentication"
                    )
                }
                try runInteractiveAuthSSH(sshArgv: sshArgv, destination: destination, marksRemoteTmuxAuthentication: true)
                didAuthenticate = true
                // Retry while the just-opened ControlMaster is warm.
                if !jsonOutput {
                    print("Authenticated; opening remote tmux mirror for \(destination)…")
                }
                continue
            }
            throw CLIError(message: "ssh-tmux: unexpected response from cmux")
        }
    }

    /// Lists remote tmux sessions without creating a mirror workspace.
    private func runRemoteTmuxList(
        invocation: RemoteTmuxInvocation,
        client: SocketClient,
        jsonOutput: Bool
    ) throws {
        var params: [String: Any] = ["host": invocation.destination]
        if let port = invocation.port { params["port"] = port }
        if let identityFile = invocation.identityFile, !identityFile.isEmpty {
            params["identity_file"] = identityFile
        }
        if let transport = invocation.transport { params["transport"] = transport }
        if let transportPort = invocation.transportPort { params["transport_port"] = transportPort }
        if let helperPath = invocation.transportHelperPath { params["transport_helper_path"] = helperPath }
        if let broker = invocation.broker { params["transport_broker"] = broker }
        if let socketName = invocation.socketName { params["socket_name"] = socketName }

        if !jsonOutput {
            print(localizedFormat(
                "cli.sshTmux.list.connecting",
                defaultValue: "Listing tmux sessions on %@… (waits while the login is in progress; Ctrl-C to stop)",
                invocation.destination
            ))
        }

        var didAuthenticate = false
        while true {
            let result = try client.sendV2(
                method: "remote.tmux.sessions",
                params: params,
                waitUntilCompletion: true
            )
            if (result["auth_required"] as? Bool) == true {
                guard !didAuthenticate else {
                    throw CLIError(message: String(
                        localized: "cli.ssh.authenticationFailed",
                        defaultValue: "SSH authentication did not open the connection. Check your SSH credentials and retry."
                    ))
                }
                guard let sshArgv = result["ssh_argv"] as? [String], !sshArgv.isEmpty else {
                    throw CLIError(message: String(
                        localized: "cli.ssh.authenticationSystemExecutableRequired",
                        defaultValue: "SSH authentication requires the system SSH executable."
                    ))
                }
                try runInteractiveAuthSSH(
                    sshArgv: sshArgv,
                    destination: invocation.destination,
                    marksRemoteTmuxAuthentication: true
                )
                didAuthenticate = true
                continue
            }

            if jsonOutput {
                print(jsonString(result))
                return
            }
            let sessions = (result["sessions"] as? [Any]) ?? []
            if sessions.isEmpty {
                print(localizedFormat(
                    "cli.sshTmux.list.empty",
                    defaultValue: "No tmux sessions found on %@.",
                    invocation.destination
                ))
                return
            }
            print(localizedFormat(
                "cli.sshTmux.list.header",
                defaultValue: "NAME  WINDOWS  ATTACHED"
            ))
            for item in sessions {
                guard let session = item as? [String: Any],
                      let name = session["name"] as? String else { continue }
                let windows = session["windows"] as? Int ?? 0
                let attached = (session["attached"] as? Bool) == true ? "yes" : "no"
                print("\(name)\t\(windows)\t\(attached)")
            }
            return
        }
    }

    /// Generic "open a workspace, SSH into the remote, bootstrap cmuxd-remote, forward socket,
    /// drop the user in a shell" pipeline. The inner loop of `cmux ssh`; also called from
    /// `cmux vm new`/`shell`/`attach` so cloud VMs reuse the exact same bootstrap.
    private func runSSHWithOptions(
        _ inputSSHOptions: SSHCommandOptions,
        relayID: String,
        relayToken: String,
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        vmIDForSplitAttach: String? = nil
    ) throws {
        var sshOptions = inputSSHOptions
        let sharingOptions = SSHConnectionSharingOptions()
        let usesImplicitManagedInteractiveShell =
            !sshOptions.skipDaemonBootstrap &&
            sshOptions.remoteCommand.arguments.isEmpty &&
            sshOptions.initialCommand == nil &&
            sshOptions.terminalProfile.kind == .shell
        // This lookup determines which program the user expects to run, but it
        // remains best-effort: a broken or slow ssh_config rule must not block
        // an otherwise-working managed SSH launch.
        let configurationTimeout: TimeInterval = 2
        let configurationResult = resolvedSSHConfigurationResult(
            for: sshOptions,
            timeout: configurationTimeout
        )
        let resolvedUserSSHConfiguration =
            configurationResult.status == 0 ? configurationResult.stdout : nil
        let resolvedOpenSSHDefaults: String?
        if configurationResult.status == 0 {
            let defaultConfigurationResult = resolvedSSHConfigurationResult(
                for: sshOptions,
                timeout: configurationTimeout,
                configurationFile: "/dev/null"
            )
            resolvedOpenSSHDefaults = defaultConfigurationResult.status == 0
                ? defaultConfigurationResult.stdout
                : nil
        } else {
            resolvedOpenSSHDefaults = nil
        }
        let fallsBackToOpenSSHInteractiveSession =
            usesImplicitManagedInteractiveShell && resolvedUserSSHConfiguration == nil
        let effectiveTerminalTransport: WorkspaceRemoteTerminalTransport =
            fallsBackToOpenSSHInteractiveSession ? .ssh : sshOptions.terminalTransport
        if configurationResult.status != 0 {
            cliDebugLog(
                "cli.ssh.config_resolution unavailable target=\(sshOptions.displayDestination) " +
                "timedOut=\(configurationResult.timedOut ? 1 : 0) status=\(configurationResult.status) " +
                "fallback=\(fallsBackToOpenSSHInteractiveSession ? "unmanaged" : "managed")"
            )
        }
        let resolvedRouteIdentifier = resolvedUserSSHConfiguration.flatMap {
            sharingOptions.routeIdentifier(fromSSHConfigOutput: $0)
        }
        sshOptions.sshOptions = sharingOptions.mergingDefaults(
            into: inputSSHOptions.sshOptions,
            userConfiguredControlOptions: resolvedUserSSHConfiguration.flatMap {
                sharingOptions.userConfiguredControlOptions(
                    fromSSHConfigOutput: $0,
                    baselineSSHConfigOutput: resolvedOpenSSHDefaults,
                    explicitOptions: inputSSHOptions.sshOptions
                )
            },
            routeSensitiveOptions: inputSSHOptions.identityFile.map { ["IdentityFile=\($0)"] } ?? [],
            // `%C` ignores proxy, identity and host-key options; a route that
            // sets them gets a master keyed by its whole resolved route.
            routeIdentifier: resolvedRouteIdentifier
        )
        if resolvedUserSSHConfiguration != nil {
            sshOptions.sshOptions = resolvedCmuxControlPathOptions(for: sshOptions)
        }
        // Treat the OpenSSH setting as the host's default interactive
        // program. Explicit cmux commands and terminal profiles continue to
        // take precedence over that default.
        let configuredInteractiveRemoteCommand =
            usesImplicitManagedInteractiveShell
                ? resolvedUserSSHConfiguration.flatMap {
                    SSHHostConfiguredRemoteCommand().configuredCommand(fromSSHConfigOutput: $0)
                }
                : nil
        if ProcessInfo.processInfo.environment["CMUX_SSH_USE_TUI"] == "1",
           !sshOptions.skipDaemonBootstrap, effectiveTerminalTransport == .ssh,
           !sshOptions.remoteCommand.disablesTTY(in: sshOptions.sshOptions,
               hostRequestTTY: resolvedUserSSHConfiguration.flatMap { sshConfigurationValue(named: "requesttty", in: $0) }) {
            try runSSHTui(options: sshOptions, configuredRemoteCommand: configuredInteractiveRemoteCommand,
                          client: client, jsonOutput: jsonOutput, idFormat: idFormat,
                          routeIdentifier: resolvedRouteIdentifier)
            return
        }
        let sshStartedAt = Date()
        func logSSHTiming(_ stage: String, extra: String = "") {
            let elapsedMs = Int(Date().timeIntervalSince(sshStartedAt) * 1000)
            let suffix = extra.isEmpty ? "" : " \(extra)"
            cliDebugLog(
                "cli.ssh.timing target=\(sshOptions.displayDestination) relayPort=\(sshOptions.remoteRelayPort) " +
                "stage=\(stage) elapsedMs=\(elapsedMs)\(suffix)"
            )
        }

        logSSHTiming("parsed")
        let terminfoSource = localXtermGhosttyTerminfoSource()
        cliDebugLog(
            "cli.ssh.timing target=\(sshOptions.displayDestination) relayPort=\(sshOptions.remoteRelayPort) " +
            "stage=terminfo elapsedMs=0 mode=deferred term=xterm-256color " +
            "source=\(terminfoSource == nil ? 0 : 1)"
        )
        let shellFeaturesValue = scopedGhosttyShellFeaturesValue()
        let remoteSSHOptions = effectiveSSHOptions(
            sshOptions.sshOptions,
            remoteRelayPort: sshOptions.remoteRelayPort
        )
        let resolvedHostRequestTTY = resolvedUserSSHConfiguration.flatMap {
            sshConfigurationValue(named: "requesttty", in: $0)
        }
        let persistedRemoteSSHOptions = sshOptions.remoteCommand
            .sshOptionsPersistingTTYRequest(
                in: remoteSSHOptions,
                hostRequestTTY: resolvedHostRequestTTY
            )
        let controlPathPreflightShellFunction = sshControlPathPreflightShellFunction(options: sshOptions)
        let initialSSHCommand = buildSSHCommandText(sshOptions)
        // For VM workspaces (Freestyle), skip the interactive bootstrap script: the russh
        // gateway forwards shell-request PTYs but stalls on exec-channel I/O, and the bootstrap
        // script is only meaningful if cmuxd-remote is participating. Let ssh open a plain
        // interactive shell instead.
        let remoteTerminalBootstrapScript: String?
        if sshOptions.skipDaemonBootstrap || fallsBackToOpenSSHInteractiveSession {
            remoteTerminalBootstrapScript = nil
        } else {
            remoteTerminalBootstrapScript = sshOptions.remoteCommand.arguments.isEmpty
                ? buildInteractiveRemoteShellScript(
                    remoteRelayPort: sshOptions.remoteRelayPort,
                    shellFeatures: shellFeaturesValue,
                    initialCommand: sshOptions.initialCommand,
                    configuredRemoteCommand: configuredInteractiveRemoteCommand,
                    terminfoSource: terminfoSource,
                    terminalProfile: sshOptions.terminalProfile
                )
                : nil
        }
        let remoteTerminalSSHCommand = buildSSHCommandText(
            sshOptions,
            remoteBootstrapScript: remoteTerminalBootstrapScript
        )
        let deferredRemoteReconnectToken = UUID().uuidString.lowercased()
        let deferredRemoteReconnectCommandScript = deferredRemoteReconnectLocalCommandScript(
            in: remoteSSHOptions,
            localCLIPath: resolvedExecutableURL()?.path,
            foregroundAuthToken: deferredRemoteReconnectToken
        )
        let combinedLocalCommandScript = combinedLocalShellScript([
            deferredRemoteReconnectCommandScript,
        ])
        let configuredForegroundAuthToken = deferredRemoteReconnectCommandScript == nil
            ? nil
            : deferredRemoteReconnectToken
        let usesPersistentFreestyleCloud =
            sshOptions.skipDaemonBootstrap &&
            sshOptions.pinWorkspaceToTop &&
            vmIDForSplitAttach != nil
        let persistentDaemonSlot = usesPersistentFreestyleCloud ? Self.persistentCloudVMSlotID : nil
        let startupInitialSSHCommand = buildSSHCommandText(
            sshOptions,
            localCommandScript: combinedLocalCommandScript
        )
        let startupRemoteTerminalSSHCommand = buildSSHCommandText(
            sshOptions,
            remoteBootstrapScript: remoteTerminalBootstrapScript,
            localCommandScript: combinedLocalCommandScript
        )
        let rawRemoteCommandSnippet = sshOptions.remoteCommand.arguments.isEmpty
            ? nil
            : buildSSHRawRemoteCommandSnippet(
                options: sshOptions,
                localCommandScript: combinedLocalCommandScript
            )
        // One-shot launchers can carry the Cloud VM password. Only a new
        // workspace's first terminal runs one, and it then deletes itself;
        // every other exit removes them here.
        let launchScripts = SSHStartupLaunchScripts(directory: FileManager.default.temporaryDirectory)
        defer { launchScripts.removeUnlaunched() }
        var initialSSHStartupCommand: String
        var remoteTerminalSSHStartupCommand: String
        if let remoteTerminalBootstrapScript, !remoteTerminalBootstrapScript.isEmpty {
            initialSSHStartupCommand = try buildBootstrapSSHStartupCommand(
                options: sshOptions,
                remoteBootstrapScript: remoteTerminalBootstrapScript,
                shellFeatures: shellFeaturesValue,
                remoteRelayPort: sshOptions.remoteRelayPort,
                localCommandScript: combinedLocalCommandScript,
                passwordCredential: sshOptions.passwordCredential,
                controlPathPreflightShellFunction: controlPathPreflightShellFunction,
                launchScripts: launchScripts
            )
            remoteTerminalSSHStartupCommand = buildReusableBootstrapSSHStartupCommand(
                options: sshOptions,
                remoteBootstrapScript: remoteTerminalBootstrapScript,
                shellFeatures: shellFeaturesValue,
                remoteRelayPort: sshOptions.remoteRelayPort,
                localCommandScript: combinedLocalCommandScript,
                passwordCredential: sshOptions.passwordCredential,
                controlPathPreflightShellFunction: controlPathPreflightShellFunction
            )
        } else if let rawRemoteCommandSnippet {
            initialSSHStartupCommand = try buildSSHStartupCommand(
                sshCommand: rawRemoteCommandSnippet,
                shellFeatures: "",
                remoteRelayPort: sshOptions.remoteRelayPort,
                isShellSnippet: true,
                passwordCredential: sshOptions.passwordCredential,
                controlPathPreflightShellFunction: controlPathPreflightShellFunction,
                launchScripts: launchScripts
            )
            remoteTerminalSSHStartupCommand = buildReusableSSHStartupCommand(
                sshCommand: rawRemoteCommandSnippet,
                shellFeatures: shellFeaturesValue,
                remoteRelayPort: sshOptions.remoteRelayPort,
                isShellSnippet: true,
                passwordCredential: sshOptions.passwordCredential,
                controlPathPreflightShellFunction: controlPathPreflightShellFunction
            )
        } else {
            initialSSHStartupCommand = try buildSSHStartupCommand(
                sshCommand: startupInitialSSHCommand,
                shellFeatures: "",
                remoteRelayPort: sshOptions.remoteRelayPort,
                passwordCredential: sshOptions.passwordCredential,
                controlPathPreflightShellFunction: controlPathPreflightShellFunction,
                launchScripts: launchScripts
            )
            remoteTerminalSSHStartupCommand = buildReusableSSHStartupCommand(
                sshCommand: startupRemoteTerminalSSHCommand,
                shellFeatures: shellFeaturesValue,
                remoteRelayPort: sshOptions.remoteRelayPort,
                passwordCredential: sshOptions.passwordCredential,
                controlPathPreflightShellFunction: controlPathPreflightShellFunction
            )
        }
        if effectiveTerminalTransport == .mosh {
            initialSSHStartupCommand = buildMoshTerminalStartupCommand(
                options: sshOptions,
                remoteBootstrapScript: remoteTerminalBootstrapScript,
                localCommandScript: combinedLocalCommandScript,
                sshFallbackCommand: initialSSHStartupCommand,
                sshFallbackLauncherPaths: launchScripts.unlaunchedPaths
            )
            remoteTerminalSSHStartupCommand = buildMoshTerminalStartupCommand(
                options: sshOptions,
                remoteBootstrapScript: remoteTerminalBootstrapScript,
                localCommandScript: combinedLocalCommandScript,
                sshFallbackCommand: remoteTerminalSSHStartupCommand
            )
        }
        let usesPersistentSSHRemoteDaemon =
            !sshOptions.skipDaemonBootstrap &&
            effectiveTerminalTransport == .ssh &&
            sshOptions.remoteCommand.arguments.isEmpty &&
            !fallsBackToOpenSSHInteractiveSession
        let reusableTerminalStartupCommand: String
        if let vmIDForSplitAttach,
           sshOptions.skipDaemonBootstrap {
            let executablePath = resolvedExecutableURL()?.path ?? (args.first ?? "cmux")
            if usesPersistentFreestyleCloud {
                reusableTerminalStartupCommand = initialSSHStartupCommand
                launchScripts.removeUnlaunched()
            } else {
                let splitAttachCommand = [
                    "env",
                    "CMUX_SSH_RECONNECT_LIMIT=${CMUX_SSH_RECONNECT_LIMIT:-\(SSHReconnectBudget().maximumLimit)}",
                    "CMUX_SSH_RECONNECT_DELAY_SECONDS=${CMUX_SSH_RECONNECT_DELAY_SECONDS:-2}",
                    shellQuote(executablePath),
                    "vm",
                    "ssh-attach",
                    "--id",
                    shellQuote(vmIDForSplitAttach),
                    "--default-freestyle-sshd",
                ].joined(separator: " ")
                reusableTerminalStartupCommand = buildReusableSSHStartupCommand(
                    sshCommand: splitAttachCommand,
                    shellFeatures: shellFeaturesValue,
                    remoteRelayPort: 0,
                    reconnectLimitDefault: SSHReconnectBudget().maximumLimit
                )
            }
        } else if usesPersistentSSHRemoteDaemon {
            func persistentAttachCommand(initialCommand: String?) -> String {
                let bootstrapScript = buildInteractiveRemoteShellScript(
                    remoteRelayPort: sshOptions.remoteRelayPort,
                    shellFeatures: shellFeaturesValue,
                    initialCommand: initialCommand,
                    configuredRemoteCommand: configuredInteractiveRemoteCommand,
                    terminfoSource: terminfoSource,
                    terminalProfile: sshOptions.terminalProfile,
                    protectsFromHangup: true
                )
                let commandB64Flag = " --command-b64 \(shellQuote(Data(bootstrapScript.utf8).base64EncodedString()))"
                let attachScriptLines = [
                    "cmux_ssh_attach_cli=\"${CMUX_BUNDLED_CLI_PATH:-}\"",
                    "if [ -z \"$cmux_ssh_attach_cli\" ] || [ ! -x \"$cmux_ssh_attach_cli\" ]; then cmux_ssh_attach_cli=\"$(command -v cmux 2>/dev/null || true)\"; fi",
                    "if [ -z \"$cmux_ssh_attach_cli\" ]; then printf '%s\\n' '[cmux] bundled CLI not found for SSH PTY attach.' >&2; exit 127; fi",
                    "cmux_ssh_attach_session_id=\"${CMUX_SSH_PTY_SESSION_ID:-ssh-$CMUX_WORKSPACE_ID-$CMUX_SURFACE_ID}\"",
                    "cmux_ssh_attach_lifecycle_id=\"${CMUX_SSH_PTY_LIFECYCLE_ID:-$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]')}\"",
                    "exec \"$cmux_ssh_attach_cli\" --socket \"$CMUX_SOCKET_PATH\" ssh-pty-attach --wait --workspace \"$CMUX_WORKSPACE_ID\" --session-id \"$cmux_ssh_attach_session_id\" --lifecycle-id \"$cmux_ssh_attach_lifecycle_id\" --attachment-id \"${CMUX_SURFACE_ID:-}\"\(commandB64Flag)",
                ]
                return "/bin/sh -c \(shellQuote(attachScriptLines.joined(separator: "\n")))"
            }
            let reusableAttachCommand = persistentAttachCommand(initialCommand: nil)
            let initialAttachCommand = sshOptions.initialCommand == nil
                ? reusableAttachCommand
                : persistentAttachCommand(initialCommand: sshOptions.initialCommand)
            reusableTerminalStartupCommand = reusableAttachCommand
            initialSSHStartupCommand = initialAttachCommand
            remoteTerminalSSHStartupCommand = reusableAttachCommand
            launchScripts.removeUnlaunched()
        } else {
            reusableTerminalStartupCommand = remoteTerminalSSHStartupCommand
        }
        cliDebugLog(
            "cli.ssh.start target=\(sshOptions.displayDestination) port=\(sshOptions.port.map(String.init) ?? "nil") " +
            "relayPort=\(sshOptions.remoteRelayPort) localSocket=\(sshOptions.localSocketPath) " +
            "controlPath=\(sshOptionValue(named: "ControlPath", in: remoteSSHOptions) ?? "nil") " +
            "workspaceName=\(sshOptions.workspaceName?.replacingOccurrences(of: " ", with: "_") ?? "nil") " +
            "terminalTransport=\(effectiveTerminalTransport.rawValue) " +
            "extraArgs=\(sshOptions.remoteCommand.arguments.count)"
        )

        let normalizedWorkspaceName = sshOptions.workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingPinnedWorkspace = sshOptions.pinWorkspaceToTop
            ? try reusableNamedWorkspace(
                named: normalizedWorkspaceName,
                windowRaw: sshOptions.windowRaw,
                expectedManagedCloudVMID: usesPersistentFreestyleCloud ? vmIDForSplitAttach : nil,
                expectedPersistentDaemonSlot: usesPersistentFreestyleCloud ? persistentDaemonSlot : nil,
                client: client
            )
            : nil
        let workspaceId: String
        let workspaceWindowId: String?
        let didCreateWorkspace: Bool
        if let existingPinnedWorkspace {
            workspaceId = existingPinnedWorkspace.workspaceId
            workspaceWindowId = existingPinnedWorkspace.windowId
            didCreateWorkspace = false
            cliDebugLog(
                "cli.ssh.workspace.reused workspace=\(String(workspaceId.prefix(8))) " +
                "window=\(workspaceWindowId.map { String($0.prefix(8)) } ?? "nil")"
            )
        } else {
            var workspaceCreateParams: [String: Any] = [
                "initial_command": initialSSHStartupCommand,
                "initial_terminal_is_remote": true,
            ]
            var initialEnvironment: [String: String] = [:]
            if let agentSocketPath = sshOptions.agentSocketPath {
                initialEnvironment["SSH_AUTH_SOCK"] = agentSocketPath
            }
            if let configuredForegroundAuthToken {
                // The first terminal can start before the remote configuration
                // exists, so hand it the token that configuration will carry.
                initialEnvironment.merge(
                    SSHForegroundAuthenticationLaunch(token: configuredForegroundAuthToken).environment
                ) { _, token in token }
            }
            if !initialEnvironment.isEmpty {
                workspaceCreateParams["initial_env"] = initialEnvironment
            }
            try applyWindowOrCallerContext(to: &workspaceCreateParams, client: client, windowRaw: sshOptions.windowRaw)

            let workspaceCreateStartedAt = Date()
            let workspaceCreate = try client.sendV2(method: "workspace.create", params: workspaceCreateParams)
            guard let createdWorkspaceId = workspaceCreate["workspace_id"] as? String, !createdWorkspaceId.isEmpty else {
                throw CLIError(message: "workspace.create did not return workspace_id")
            }
            workspaceId = createdWorkspaceId
            workspaceWindowId = (workspaceCreate["window_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            didCreateWorkspace = true
            cliDebugLog(
                "cli.ssh.workspace.created workspace=\(String(workspaceId.prefix(8))) " +
                "window=\(workspaceWindowId.map { String($0.prefix(8)) } ?? "nil")"
            )
            cliDebugLog(
                "cli.ssh.timing target=\(sshOptions.displayDestination) relayPort=\(sshOptions.remoteRelayPort) " +
                "workspace=\(String(workspaceId.prefix(8))) stage=workspace.create elapsedMs=\(Int(Date().timeIntervalSince(workspaceCreateStartedAt) * 1000))"
            )
        }
        let configuredPayload: [String: Any]
        do {
            if didCreateWorkspace,
               let workspaceName = normalizedWorkspaceName,
               !workspaceName.isEmpty {
                _ = try client.sendV2(method: "workspace.rename", params: [
                    "workspace_id": workspaceId,
                    "title": workspaceName,
                ])
            }
            if sshOptions.pinWorkspaceToTop {
                try pinWorkspaceToTop(workspaceId: workspaceId, windowId: workspaceWindowId, client: client)
            }

            var configureParams: [String: Any] = [
                "workspace_id": workspaceId,
                "destination": sshOptions.destination,
                // Persist the transport these startup commands actually use;
                // config-resolution failure turns an implicit Mosh request
                // into an unmanaged OpenSSH terminal.
                "terminal_transport": effectiveTerminalTransport.rawValue,
                "terminal_profile": sshOptions.terminalProfile.kind.rawValue,
                "auto_connect": usesPersistentSSHRemoteDaemon || deferredRemoteReconnectCommandScript == nil,
            ]
            if let tmuxSessionName = sshOptions.terminalProfile.tmuxSessionName {
                configureParams["terminal_tmux_session"] = tmuxSessionName
            }
            if let configuredInteractiveRemoteCommand {
                configureParams["configured_remote_command"] = configuredInteractiveRemoteCommand
            }
            if !usesPersistentSSHRemoteDaemon, let configuredForegroundAuthToken {
                configureParams["foreground_auth_token"] = configuredForegroundAuthToken
            }
            if let port = sshOptions.port {
                configureParams["port"] = port
            }
            if let identityFile = normalizedSSHIdentityPath(sshOptions.identityFile) {
                configureParams["identity_file"] = identityFile
            }
            if !persistedRemoteSSHOptions.isEmpty {
                configureParams["ssh_options"] = persistedRemoteSSHOptions
            }
            if let agentSocketPath = sshOptions.agentSocketPath {
                configureParams["ssh_auth_sock"] = agentSocketPath
            }
            if sshOptions.remoteRelayPort > 0 {
                configureParams["relay_port"] = sshOptions.remoteRelayPort
                configureParams["relay_id"] = relayID
                configureParams["relay_token"] = relayToken
                configureParams["local_socket_path"] = sshOptions.localSocketPath
            }
            if let daemon = sshOptions.daemonWebSocketEndpoint {
                configureParams["daemon_websocket_url"] = daemon.url
                configureParams["daemon_websocket_headers"] = daemon.headers
                configureParams["daemon_websocket_token"] = daemon.token
                configureParams["daemon_websocket_session_id"] = daemon.sessionId
                configureParams["daemon_websocket_expires_at_unix"] = daemon.expiresAtUnix
                configureParams["local_socket_path"] = sshOptions.localSocketPath
            }
            if let vmIDForSplitAttach {
                configureParams["managed_cloud_vm_id"] = vmIDForSplitAttach
            }
            configureParams["terminal_startup_command"] = reusableTerminalStartupCommand
            if sshOptions.skipDaemonBootstrap {
                configureParams["skip_daemon_bootstrap"] = true
            }
            if let persistentDaemonSlot {
                configureParams["preserve_after_terminal_exit"] = true
                configureParams["persistent_daemon_slot"] = persistentDaemonSlot
            } else if usesPersistentSSHRemoteDaemon {
                configureParams["preserve_after_terminal_exit"] = true
            }

            cliDebugLog(
                "cli.ssh.remote.configure workspace=\(String(workspaceId.prefix(8))) " +
                "target=\(sshOptions.displayDestination) relayPort=\(sshOptions.remoteRelayPort) " +
                "controlPath=\(sshOptionValue(named: "ControlPath", in: remoteSSHOptions) ?? "nil") " +
                "deferredReconnect=\(deferredRemoteReconnectCommandScript == nil ? 0 : 1) " +
                "sshOptions=\(persistedRemoteSSHOptions.joined(separator: "|"))"
            )
            let configureStartedAt = Date()
            configuredPayload = try client.sendV2(method: "workspace.remote.configure", params: configureParams)
            var selectParams: [String: Any] = ["workspace_id": workspaceId]
            if let workspaceWindowId, !workspaceWindowId.isEmpty {
                selectParams["window_id"] = workspaceWindowId
            }
            if !sshOptions.noFocus {
                let selectStartedAt = Date()
                _ = try client.sendV2(method: "workspace.select", params: selectParams)
                cliDebugLog(
                    "cli.ssh.timing target=\(sshOptions.displayDestination) relayPort=\(sshOptions.remoteRelayPort) " +
                    "workspace=\(String(workspaceId.prefix(8))) stage=workspace.select elapsedMs=\(Int(Date().timeIntervalSince(selectStartedAt) * 1000))"
                )
            }
            if !didCreateWorkspace,
               sshOptions.pinWorkspaceToTop {
                let surfaceId = try resolveSurfaceId(nil, workspaceId: workspaceId, client: client)
                let reconnectStartedAt = Date()
                _ = try client.sendV2(method: "workspace.remote.reconnect", params: [
                    "workspace_id": workspaceId,
                    "surface_id": surfaceId,
                ])
                cliDebugLog(
                    "cli.ssh.timing target=\(sshOptions.displayDestination) relayPort=\(sshOptions.remoteRelayPort) " +
                    "workspace=\(String(workspaceId.prefix(8))) surface=\(String(surfaceId.prefix(8))) " +
                    "stage=workspace.remote.reconnect elapsedMs=\(Int(Date().timeIntervalSince(reconnectStartedAt) * 1000))"
                )
            }
            let remoteState = ((configuredPayload["remote"] as? [String: Any])?["state"] as? String) ?? "unknown"
            cliDebugLog(
                "cli.ssh.remote.configure.ok workspace=\(String(workspaceId.prefix(8))) state=\(remoteState)"
            )
            cliDebugLog(
                "cli.ssh.timing target=\(sshOptions.displayDestination) relayPort=\(sshOptions.remoteRelayPort) " +
                "workspace=\(String(workspaceId.prefix(8))) stage=workspace.remote.configure elapsedMs=\(Int(Date().timeIntervalSince(configureStartedAt) * 1000))"
            )
        } catch {
            cliDebugLog(
                "cli.ssh.remote.configure.error workspace=\(String(workspaceId.prefix(8))) error=\(String(describing: error))"
            )
            // Roll back only when the app answered with an error. A dropped
            // connection or a missing reply says nothing about whether the
            // request ran, and the new terminal may already be connecting, so
            // the workspace stays open and keeps its launcher (#21405).
            if didCreateWorkspace,
               (error as? CLIError)?.isStructuredProtocolResponse != true {
                launchScripts.handOff()
                let note = "Note: workspace \(workspaceId) stays open; cmux did not answer its setup request\n"
                cliWriteStderr(Data(note.utf8))
            } else if didCreateWorkspace {
                do {
                    _ = try client.sendV2(method: "workspace.close", params: ["workspace_id": workspaceId])
                } catch {
                    let warning = "Warning: failed to rollback workspace \(workspaceId): \(error)\n"
                    cliWriteStderr(Data(warning.utf8))
                }
            }
            throw error
        }
        if didCreateWorkspace {
            // The new workspace's first terminal runs the launcher, which deletes itself.
            launchScripts.handOff()
        }

        var payload = configuredPayload

        let redactsCommandPayload = sshOptions.destination != sshOptions.displayDestination || sshOptions.passwordCredential?.isEmpty == false
        if redactsCommandPayload {
            payload["ssh_command"] = "<redacted>"
            payload["ssh_terminal_command"] = "<redacted>"
            payload["ssh_startup_command"] = "<redacted>"
            payload["ssh_terminal_startup_command"] = "<redacted>"
        } else {
            payload["ssh_command"] = initialSSHCommand
            payload["ssh_terminal_command"] = remoteTerminalSSHCommand
            payload["ssh_startup_command"] = initialSSHStartupCommand
            payload["ssh_terminal_startup_command"] = reusableTerminalStartupCommand
        }
        payload["ssh_env_overrides"] = [
            "GHOSTTY_SHELL_FEATURES": shellFeaturesValue,
        ]
        payload["remote_relay_port"] = sshOptions.remoteRelayPort
        payload["terminal_transport"] = effectiveTerminalTransport.rawValue
        payload["terminal_profile"] = sshOptions.terminalProfile.kind.rawValue
        if let tmuxSessionName = sshOptions.terminalProfile.tmuxSessionName {
            payload["terminal_tmux_session"] = tmuxSessionName
        }
        if let persistentDaemonSlot {
            payload["persistent_daemon_slot"] = persistentDaemonSlot
        }
        logSSHTiming("complete", extra: "workspace=\(String(workspaceId.prefix(8)))")
        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
        } else {
            let workspaceHandle = formatHandle(payload, kind: "workspace", idFormat: idFormat) ?? workspaceId
            let remote = payload["remote"] as? [String: Any]
            let state = (remote?["state"] as? String) ?? "unknown"
            print("OK workspace=\(workspaceHandle) target=\(sshOptions.displayDestination) state=\(state)")
        }
    }

    private func reusableNamedWorkspace(
        named rawName: String?,
        windowRaw: String?,
        expectedManagedCloudVMID: String? = nil,
        expectedPersistentDaemonSlot: String? = nil,
        client: SocketClient
    ) throws -> (workspaceId: String, windowId: String?)? {
        guard let name = rawName, !name.isEmpty else { return nil }
        var params: [String: Any] = [:]
        try applyWindowOrCallerContext(to: &params, client: client, windowRaw: windowRaw)
        let payload = try client.sendV2(method: "workspace.list", params: params)
        let workspaces = payload["workspaces"] as? [[String: Any]] ?? []
        var firstMatch: [String: Any]?
        var firstPinnedMatch: [String: Any]?
        let requiresRemoteIdentity = expectedManagedCloudVMID != nil || expectedPersistentDaemonSlot != nil
        for workspace in workspaces {
            guard (workspace["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == name else {
                continue
            }
            if requiresRemoteIdentity {
                let remote = workspace["remote"] as? [String: Any]
                guard expectedManagedCloudVMID == normalizedOptionalWorkspaceString(remote?["managed_cloud_vm_id"]),
                      expectedPersistentDaemonSlot == normalizedOptionalWorkspaceString(remote?["persistent_daemon_slot"]) else {
                    continue
                }
            }
            if firstMatch == nil {
                firstMatch = workspace
            }
            if firstPinnedMatch == nil, workspaceIsPinned(workspace) {
                firstPinnedMatch = workspace
            }
            if firstPinnedMatch != nil {
                break
            }
        }
        let match = firstPinnedMatch ?? firstMatch
        guard let workspaceId = match?["id"] as? String, !workspaceId.isEmpty else {
            return nil
        }
        let windowId = (match?["window_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (workspaceId, windowId?.isEmpty == false ? windowId : nil)
    }

    private func workspaceIsPinned(_ workspace: [String: Any]) -> Bool {
        (workspace["pinned"] as? Bool) == true || (workspace["is_pinned"] as? Bool) == true
    }

    private func normalizedOptionalWorkspaceString(_ value: Any?) -> String? {
        let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    func pinWorkspaceToTop(workspaceId: String, windowId: String?, client: SocketClient) throws {
        var params: [String: Any] = ["workspace_id": workspaceId]
        if let windowId, !windowId.isEmpty {
            params["window_id"] = windowId
        }

        var pinParams = params
        pinParams["action"] = "pin"
        _ = try client.sendV2(method: "workspace.action", params: pinParams)

        var moveParams = params
        moveParams["action"] = "move_top"
        _ = try client.sendV2(method: "workspace.action", params: moveParams)
    }

    private func parseSSHCommandOptions(
        _ commandArgs: [String],
        localSocketPath: String = "",
        remoteRelayPort: Int = 0,
        windowOverride: String? = nil,
        defaultTerminalTransport: WorkspaceRemoteTerminalTransport = .ssh,
        terminalProfile defaultTerminalProfile: WorkspaceRemoteTerminalProfile = .shell
    ) throws -> SSHCommandOptions {
        var destination: String?
        var port: Int?
        var identityFile: String?
        var workspaceName: String?
        var initialCommand: String?
        var windowRaw: String?
        var focus: Bool?
        var sshOptions: [String] = []
        var undelimitedRemoteCommandArguments: [String] = []
        var delimitedRemoteCommandArguments: [String]?
        var terminalTransport = defaultTerminalTransport
        var terminalProfile = defaultTerminalProfile
        var forwardAgentOverride: Bool?

        var passthrough = false
        var index = 0
        while index < commandArgs.count {
            let arg = commandArgs[index]
            if passthrough {
                delimitedRemoteCommandArguments?.append(arg)
                index += 1
                continue
            }

            switch arg {
            case "--":
                passthrough = true
                delimitedRemoteCommandArguments = []
                index += 1
            case "--port":
                guard index + 1 < commandArgs.count else {
                    throw CLIError(message: "ssh: --port requires a value")
                }
                guard let parsed = Int(commandArgs[index + 1]), parsed > 0, parsed <= 65535 else {
                    throw CLIError(message: "ssh: --port must be 1-65535")
                }
                port = parsed
                index += 2
            case "--identity":
                guard index + 1 < commandArgs.count else {
                    throw CLIError(message: "ssh: --identity requires a path")
                }
                identityFile = commandArgs[index + 1]
                index += 2
            case "--name":
                guard index + 1 < commandArgs.count else {
                    throw CLIError(message: "ssh: --name requires a workspace title")
                }
                workspaceName = commandArgs[index + 1]
                index += 2
            case "--command":
                guard index + 1 < commandArgs.count else {
                    throw CLIError(message: String(localized: "cli.ssh.error.commandRequiresText", defaultValue: "ssh: --command requires non-empty command text"))
                }
                let command = commandArgs[index + 1]
                guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw CLIError(message: String(localized: "cli.ssh.error.commandRequiresText", defaultValue: "ssh: --command requires non-empty command text"))
                }
                initialCommand = command
                index += 2
            case "--window":
                guard index + 1 < commandArgs.count else {
                    throw CLIError(message: "ssh: --window requires a window id")
                }
                windowRaw = commandArgs[index + 1]
                index += 2
            case _ where arg == "--no-focus" || arg == "--focus" || arg.hasPrefix("--focus="):
                let flag = try Self.openFocusFlag(in: commandArgs, at: index, command: "ssh")
                focus = flag?.focus
                index += flag?.consumed ?? 1
            case "-A", "--forward-agent":
                forwardAgentOverride = true
                index += 1
            case "-a", "--no-forward-agent":
                forwardAgentOverride = false
                index += 1
            case "--ssh-option":
                guard index + 1 < commandArgs.count else {
                    throw CLIError(message: "ssh: --ssh-option requires a value")
                }
                let value = commandArgs[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    sshOptions.append(value)
                }
                index += 2
            case "--transport":
                guard index + 1 < commandArgs.count,
                      let parsed = WorkspaceRemoteTerminalTransport(cliValue: commandArgs[index + 1]) else {
                    throw CLIError(message: String(
                        localized: "cli.ssh.transport.invalid",
                        defaultValue: "ssh: --transport must be followed by 'ssh' or 'mosh'"
                    ))
                }
                terminalTransport = parsed
                index += 2
            case "--session" where terminalProfile.kind == .tmux:
                guard index + 1 < commandArgs.count,
                      let parsed = WorkspaceRemoteTerminalProfile(
                          kind: .tmux,
                          tmuxSessionName: commandArgs[index + 1]
                      ) else {
                    throw CLIError(message: String(
                        localized: "cli.moshTmux.session.invalid",
                        defaultValue: "mosh-tmux: --session requires a non-empty session name without hidden characters"
                    ))
                }
                terminalProfile = parsed
                index += 2
            default:
                if arg.hasPrefix("--") {
                    throw CLIError(message: "ssh: unknown flag '\(arg)'")
                }
                if destination == nil {
                    if arg.hasPrefix("-") {
                        throw CLIError(
                            message: "ssh: destination must be <user@host>. Use --port/--identity/--ssh-option for SSH flags and `--` for remote command args."
                        )
                    }
                    destination = arg
                } else {
                    undelimitedRemoteCommandArguments.append(arg)
                }
                index += 1
            }
        }

        guard let destination else {
            throw CLIError(message: "ssh requires a destination (example: cmux ssh user@host)")
        }
        let leadingRemoteOptionArguments = undelimitedRemoteCommandArguments.prefix {
            $0.hasPrefix("-")
        }
        if let mixedTTYCluster = leadingRemoteOptionArguments.first(
            where: isMixedTTYOptionCluster
        ) {
            throw CLIError(message: String.localizedStringWithFormat(
                String(
                    localized: "cli.ssh.error.mixedTTYOptionCluster",
                    defaultValue: "ssh: mixed short-option cluster '%@' is not supported after the destination; use --ssh-option for SSH flags or -- for remote command arguments"
                ),
                mixedTTYCluster
            ))
        }
        let remoteCommand = SSHRemoteCommand(
            undelimitedArguments: undelimitedRemoteCommandArguments,
            delimitedArguments: delimitedRemoteCommandArguments
        )
        guard terminalProfile.kind == .shell || remoteCommand.arguments.isEmpty else {
            throw CLIError(message: String(
                localized: "cli.moshTmux.arguments.invalid",
                defaultValue: "mosh-tmux accepts a destination and --session, not a separate remote command"
            ))
        }
        if initialCommand != nil, !remoteCommand.arguments.isEmpty {
            throw CLIError(message: String(localized: "cli.ssh.error.commandConflict", defaultValue: "ssh: --command cannot be combined with trailing remote command arguments"))
        }
        let agentForwarding = resolvedSSHAgentForwarding(
            sshOptions: sshOptions,
            override: forwardAgentOverride
        )
        return SSHCommandOptions(
            destination: destination,
            port: port,
            identityFile: identityFile,
            workspaceName: workspaceName,
            initialCommand: initialCommand,
            windowRaw: windowRaw ?? windowOverride,
            // `cmux ssh` is an explicit interactive navigation command. Keep
            // its historical behavior of selecting the connected workspace
            // unless the caller passes `--no-focus`; script/agent callers can
            // opt out explicitly without silently leaving the new pane behind.
            noFocus: focus == false,
            sshOptions: agentForwarding.sshOptions,
            remoteCommand: remoteCommand,
            terminalTransport: terminalTransport,
            terminalProfile: terminalProfile,
            agentSocketPath: agentForwarding.agentSocketPath,
            localSocketPath: localSocketPath,
            remoteRelayPort: remoteRelayPort
        )
    }

    private func resolvedSSHAgentForwarding(
        sshOptions: [String],
        override: Bool?
    ) -> (sshOptions: [String], agentSocketPath: String?) {
        let forwardAgentValue: String?
        var resolvedOptions = sshOptions

        if let override {
            resolvedOptions = sshOptionsRemovingForwardAgent(resolvedOptions)
            resolvedOptions.append("ForwardAgent=\(override ? "yes" : "no")")
            forwardAgentValue = override ? "yes" : nil
        } else if let explicitForwardAgent = sshForwardAgentValue(in: resolvedOptions) {
            forwardAgentValue = explicitForwardAgent
        } else {
            forwardAgentValue = nil
        }

        let resolver = SSHAgentSocketResolver()
        let explicitAgentSocketPath = forwardAgentValue
            .flatMap(resolver.agentSocketPath(forForwardAgentValue:))
            .flatMap(existingSSHAgentSocketPath)
        let agentSocketPath = explicitAgentSocketPath
            ?? existingSSHAgentSocketPath(ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"])
        return (resolvedOptions, agentSocketPath)
    }

    private func sshOptionsRemovingForwardAgent(_ options: [String]) -> [String] {
        SSHAgentSocketResolver().removingOptions(named: "ForwardAgent", from: options)
    }

    private func sshForwardAgentValue(in options: [String]) -> String? {
        SSHAgentSocketResolver().optionValue(named: "ForwardAgent", in: options)
    }

    /// Returns a normalized agent socket path only when it currently exists.
    private func existingSSHAgentSocketPath(_ value: String?) -> String? {
        guard let path = SSHAgentSocketResolver().normalizedAgentSocketPath(value),
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return path
    }

    func buildSSHCommandText(
        _ options: SSHCommandOptions,
        remoteBootstrapScript: String? = nil,
        localCommandScript: String? = nil
    ) -> String {
        buildSSHCommandArguments(
            options,
            remoteBootstrapScript: remoteBootstrapScript,
            localCommandScript: localCommandScript
        )
        .map(shellQuote)
        .joined(separator: " ")
    }

    private func buildSSHCommandArguments(
        _ options: SSHCommandOptions,
        remoteBootstrapScript: String? = nil,
        localCommandScript: String? = nil
    ) -> [String] {
        let trimmedRemoteBootstrap = remoteBootstrapScript?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suppliesRemoteCommand =
            !options.remoteCommand.arguments.isEmpty ||
            trimmedRemoteBootstrap?.isEmpty == false
        let invocationOptions = suppliesRemoteCommand
            ? sshCommandOptionsWithoutRemoteCommand(options)
            : options
        var parts = baseSSHArguments(
            invocationOptions,
            localCommandScript: localCommandScript
        )

        if options.remoteCommand.arguments.isEmpty {
            if let trimmedRemoteBootstrap, !trimmedRemoteBootstrap.isEmpty {
                let remoteCommand = openSSHRemoteCommandValue(
                    shellScript: encodedRemoteBootstrapCommand(
                        trimmedRemoteBootstrap,
                        remoteRelayPort: options.remoteRelayPort
                    )
                )
                parts += ["-o", "RemoteCommand=\(remoteCommand)"]
            }
            parts.append(contentsOf: options.effectiveTTYRequestArguments)
            parts.append(options.destination)
        } else {
            parts = sshArgumentsOverridingHostRemoteCommand(parts)
            parts.append(contentsOf: options.remoteCommand.ttyRequestArguments)
            parts.append(options.destination)
            if options.remoteCommand.usesArgumentSeparator {
                parts.append("--")
            }
            parts.append(contentsOf: options.remoteCommand.arguments)
        }
        return parts
    }

    func buildBootstrapSSHStartupCommand(
        options: SSHCommandOptions,
        remoteBootstrapScript: String,
        shellFeatures: String,
        remoteRelayPort: Int,
        localCommandScript: String? = nil,
        passwordCredential: String? = nil,
        controlPathPreflightShellFunction: String? = nil,
        launchScripts: SSHStartupLaunchScripts
    ) throws -> String {
        let commandSnippet = buildSSHBootstrapCommandSnippet(
            options: options,
            remoteBootstrapScript: remoteBootstrapScript,
            localCommandScript: localCommandScript
        )
        return try buildSSHStartupCommand(
            sshCommand: commandSnippet,
            shellFeatures: shellFeatures,
            remoteRelayPort: remoteRelayPort,
            isShellSnippet: true,
            passwordCredential: passwordCredential,
            controlPathPreflightShellFunction: controlPathPreflightShellFunction,
            launchScripts: launchScripts
        )
    }

    func buildReusableBootstrapSSHStartupCommand(
        options: SSHCommandOptions,
        remoteBootstrapScript: String,
        shellFeatures: String,
        remoteRelayPort: Int,
        localCommandScript: String? = nil,
        passwordCredential: String? = nil,
        controlPathPreflightShellFunction: String? = nil
    ) -> String {
        let commandSnippet = buildSSHBootstrapCommandSnippet(
            options: options,
            remoteBootstrapScript: remoteBootstrapScript,
            localCommandScript: localCommandScript
        )
        return buildReusableSSHStartupCommand(
            sshCommand: commandSnippet,
            shellFeatures: shellFeatures,
            remoteRelayPort: remoteRelayPort,
            isShellSnippet: true,
            passwordCredential: passwordCredential,
            controlPathPreflightShellFunction: controlPathPreflightShellFunction
        )
    }

    private func buildSSHBootstrapCommandSnippet(
        options: SSHCommandOptions,
        remoteBootstrapScript: String,
        localCommandScript: String? = nil
    ) -> String {
        let invocationOptions = sshCommandOptionsWithoutRemoteCommand(options)
        guard let staging = RemoteBootstrapStagingCommandBuilder(
            installerSSHArguments: sshArgumentsOverridingHostRemoteCommand(
                baseSSHArguments(invocationOptions, localCommandScript: localCommandScript)
            ),
            destination: options.destination,
            remoteRelayPort: options.remoteRelayPort,
            bootstrapScript: remoteBootstrapScript
        ) else {
            return ""
        }
        let sessionSSHPrefix = baseSSHArguments(invocationOptions)
            .map(shellQuote)
            .joined(separator: " ")
        let remoteCommandTemplate = openSSHRemoteCommandValue(
            shellScript: stagedRemoteBootstrapCommandShell(
                remoteRelayPort: options.remoteRelayPort
            )
        )
        var lines: [String] = [
            staging.preparationShellScript,
            "if [ \"$cmux_remote_install_status\" -ne 0 ]; then",
            "  exit \"$cmux_remote_install_status\"",
            "fi",
            "unset cmux_remote_install_status",
            "cmux_workspace_id=\"${CMUX_WORKSPACE_ID:-}\"",
            "cmux_surface_id=\"${CMUX_SURFACE_ID:-}\"",
            "cmux_terminal_lifecycle_id=\"${CMUX_TERMINAL_LIFECYCLE_ID:-}\"",
            "cmux_ssh_attempt_id=\"${CMUX_SSH_ATTEMPT_ID:-}\"",
            "cmux_remote_command_template=\(shellQuote(remoteCommandTemplate))",
            "cmux_remote_command=\"$(printf '%s' \"$cmux_remote_command_template\" | sed \"s/__CMUX_WORKSPACE_ID__/$cmux_workspace_id/g; s/__CMUX_SURFACE_ID__/$cmux_surface_id/g; s/__CMUX_TERMINAL_LIFECYCLE_ID__/$cmux_terminal_lifecycle_id/g; s/__CMUX_SSH_ATTEMPT_ID__/$cmux_ssh_attempt_id/g\")\"",
        ]

        var sshInvocation = "command \(sessionSSHPrefix) -o \"RemoteCommand=$cmux_remote_command\""
        if !options.effectiveTTYRequestArguments.isEmpty {
            sshInvocation += " " + options.effectiveTTYRequestArguments.map(shellQuote).joined(separator: " ")
        }
        sshInvocation += " " + shellQuote(options.destination)
        lines.append(sshInvocation)
        return lines.joined(separator: "\n")
    }

    /// Runs the authoritative readiness report alongside a caller-supplied
    /// OpenSSH remote command. The resulting positional command is still
    /// executed by the account's login shell, matching OpenSSH's normal command
    /// mode.
    private func buildSSHRawRemoteCommandSnippet(
        options: SSHCommandOptions,
        localCommandScript: String?
    ) -> String {
        let sshPrefix = (
            sshArgumentsOverridingHostRemoteCommand(
                baseSSHArguments(options, localCommandScript: localCommandScript)
            ) + options.remoteCommand.ttyRequestArguments
        )
        .map(shellQuote)
        .joined(separator: " ")
        // Raw commands intentionally skip remote bootstrap staging. Give a
        // concurrently installed daemon/CLI a bounded window to become ready
        // without delaying or suppressing the caller's command.
        let readinessTemplate = posixShellCommand(
            (
                ["trap 'exit 0' HUP INT TERM"] +
                remoteBootstrapTTYCaptureLines(
                    remoteRelayPort: options.remoteRelayPort,
                    includeRelayRPC: false
                ) +
                remoteTerminalConnectedReportLines(
                    remoteRelayPort: options.remoteRelayPort,
                    maximumAttempts: 120,
                    retryDelaySeconds: 0.25
                )
            ).joined(separator: "\n")
        )
        let originalRemoteCommand = options.remoteCommand.arguments.joined(separator: " ")
        let remoteCommandPrefix = [
            "cmux_remote_readiness_pid=",
            "cmux_remote_readiness_cleanup() {",
            "  if [ -n \"${cmux_remote_readiness_pid:-}\" ]; then",
            "    kill \"$cmux_remote_readiness_pid\" >/dev/null 2>&1 || true",
            "    wait \"$cmux_remote_readiness_pid\" >/dev/null 2>&1 || true",
            "    cmux_remote_readiness_pid=",
            "  fi",
            "}",
            "trap 'cmux_remote_readiness_cleanup' EXIT",
            "trap 'exit 129' HUP",
            "trap 'exit 130' INT",
            "trap 'exit 143' TERM",
        ].joined(separator: "\n") + "\n"
        let remoteCommandBetween = " </dev/null >/dev/null 2>&1 &\n" + [
            "cmux_remote_readiness_pid=$!",
            "(",
        ].joined(separator: "\n") + "\n"
        let remoteCommandSuffix = "\n" + [
            ")",
            "cmux_user_remote_command_status=$?",
            "cmux_remote_readiness_cleanup",
            "trap - EXIT HUP INT TERM",
            "exit \"$cmux_user_remote_command_status\"",
        ].joined(separator: "\n")
        let lines = [
            "cmux_workspace_id=\"${CMUX_WORKSPACE_ID:-}\"",
            "cmux_surface_id=\"${CMUX_SURFACE_ID:-}\"",
            "cmux_terminal_lifecycle_id=\"${CMUX_TERMINAL_LIFECYCLE_ID:-}\"",
            "cmux_ssh_attempt_id=\"${CMUX_SSH_ATTEMPT_ID:-}\"",
            "cmux_remote_readiness_template=\(shellQuote(readinessTemplate))",
            "cmux_remote_readiness=\"$(printf '%s' \"$cmux_remote_readiness_template\" | sed \"s/__CMUX_WORKSPACE_ID__/$cmux_workspace_id/g; s/__CMUX_SURFACE_ID__/$cmux_surface_id/g; s/__CMUX_TERMINAL_LIFECYCLE_ID__/$cmux_terminal_lifecycle_id/g; s/__CMUX_SSH_ATTEMPT_ID__/$cmux_ssh_attempt_id/g\")\"",
            "cmux_user_remote_command=\(shellQuote(originalRemoteCommand))",
            "cmux_remote_command=\(shellQuote(remoteCommandPrefix))\"$cmux_remote_readiness\"\(shellQuote(remoteCommandBetween))\"$cmux_user_remote_command\"\(shellQuote(remoteCommandSuffix))",
            "command \(sshPrefix) \(shellQuote(options.destination))" +
                (options.remoteCommand.usesArgumentSeparator ? " --" : "") +
                " \"$cmux_remote_command\"",
        ]
        return lines.joined(separator: "\n")
    }

    private func stagedRemoteBootstrapCommandShell(
        remoteRelayPort: Int
    ) -> String {
        var lines = remoteBootstrapTTYCaptureLines(remoteRelayPort: remoteRelayPort, includeRelayRPC: true)
        lines += remoteTerminalConnectedReportLines(remoteRelayPort: remoteRelayPort)
        lines.append("/bin/sh \"$HOME/.cmux/relay/\(remoteRelayPort).bootstrap.sh\"")
        return lines.joined(separator: "\n")
    }

    private func remoteBootstrapTTYCaptureLines(
        remoteRelayPort: Int,
        includeRelayRPC: Bool
    ) -> [String] {
        guard remoteRelayPort > 0 else { return [] }

        var lines: [String] = [
            "cmux_bootstrap_tty=\"$(tty 2>/dev/null || true)\"",
            "cmux_bootstrap_tty=\"${cmux_bootstrap_tty##*/}\"",
            "if [ -n \"$cmux_bootstrap_tty\" ] && [ \"$cmux_bootstrap_tty\" != \"not a tty\" ]; then",
            "  mkdir -p \"$HOME/.cmux/relay\" >/dev/null 2>&1 || true",
            "  printf '%s' \"$cmux_bootstrap_tty\" > \"$HOME/.cmux/relay/\(remoteRelayPort).tty\" 2>/dev/null || true",
            "  export CMUX_BOOTSTRAP_TTY=\"$cmux_bootstrap_tty\"",
        ]

        if includeRelayRPC {
            lines += [
                "  cmux_relay_cli=\"$HOME/.cmux/bin/cmux\"",
                "  if [ ! -x \"$cmux_relay_cli\" ]; then cmux_relay_cli=\"$(command -v cmux 2>/dev/null || true)\"; fi",
                "  if [ -n \"$cmux_relay_cli\" ]; then",
                "    ( cmux_relay_report_tty='{\"workspace_id\":\"__CMUX_WORKSPACE_ID__\",\"tty_name\":\"'$cmux_bootstrap_tty'\",\"terminal_lifecycle_id\":\"__CMUX_TERMINAL_LIFECYCLE_ID__\",\"attempt_id\":\"__CMUX_SSH_ATTEMPT_ID__\"}'",
                "      cmux_relay_ports_kick='{\"workspace_id\":\"__CMUX_WORKSPACE_ID__\",\"reason\":\"command\"}'",
                "      if [ -n \"__CMUX_SURFACE_ID__\" ]; then",
                "        cmux_relay_report_tty='{\"workspace_id\":\"__CMUX_WORKSPACE_ID__\",\"surface_id\":\"__CMUX_SURFACE_ID__\",\"tty_name\":\"'$cmux_bootstrap_tty'\",\"terminal_lifecycle_id\":\"__CMUX_TERMINAL_LIFECYCLE_ID__\",\"attempt_id\":\"__CMUX_SSH_ATTEMPT_ID__\"}'",
                "        cmux_relay_ports_kick='{\"workspace_id\":\"__CMUX_WORKSPACE_ID__\",\"surface_id\":\"__CMUX_SURFACE_ID__\",\"reason\":\"command\"}'",
                "      fi",
                "      env -u CMUX_SOCKET CMUX_SOCKET_PATH=\"127.0.0.1:\(remoteRelayPort)\" \"$cmux_relay_cli\" rpc surface.report_tty \"$cmux_relay_report_tty\" >/dev/null 2>&1 || true",
                "      env -u CMUX_SOCKET CMUX_SOCKET_PATH=\"127.0.0.1:\(remoteRelayPort)\" \"$cmux_relay_cli\" rpc surface.ports_kick \"$cmux_relay_ports_kick\" >/dev/null 2>&1 || true",
                "    ) </dev/null >/dev/null 2>&1 & unset cmux_relay_cli",
                "  fi",
            ]
        }

        lines.append("fi")
        return lines
    }

    private func remoteTerminalConnectedReportLines(
        remoteRelayPort: Int,
        maximumAttempts: Int = 4,
        retryDelaySeconds: Double = 0.1
    ) -> [String] {
        guard remoteRelayPort > 0 else { return [] }
        return [
            "if [ -n \"__CMUX_SURFACE_ID__\" ]; then",
            "  cmux_relay_terminal_connected='{\"workspace_id\":\"__CMUX_WORKSPACE_ID__\",\"surface_id\":\"__CMUX_SURFACE_ID__\",\"relay_port\":\(remoteRelayPort),\"terminal_lifecycle_id\":\"__CMUX_TERMINAL_LIFECYCLE_ID__\",\"attempt_id\":\"__CMUX_SSH_ATTEMPT_ID__\"}'",
            "  cmux_relay_terminal_connected_acknowledged=0",
            "  cmux_relay_terminal_connected_retry=0",
            "  while [ \"$cmux_relay_terminal_connected_retry\" -lt \(maximumAttempts) ]; do",
            "    cmux_relay_cli=\"$HOME/.cmux/bin/cmux\"",
            "    if [ ! -x \"$cmux_relay_cli\" ]; then cmux_relay_cli=\"$(command -v cmux 2>/dev/null || true)\"; fi",
            "    if [ -n \"$cmux_relay_cli\" ] && env -u CMUX_SOCKET CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC=0.5 CMUX_SOCKET_PATH=\"127.0.0.1:\(remoteRelayPort)\" \"$cmux_relay_cli\" rpc workspace.remote.terminal_session_connected \"$cmux_relay_terminal_connected\" >/dev/null 2>&1; then",
            "      cmux_relay_terminal_connected_acknowledged=1",
            "      break",
            "    fi",
            "    cmux_relay_terminal_connected_retry=$((cmux_relay_terminal_connected_retry + 1))",
            "    if [ \"$cmux_relay_terminal_connected_retry\" -lt \(maximumAttempts) ]; then /bin/sleep \(retryDelaySeconds); fi",
            "  done",
            "  if [ \"$cmux_relay_terminal_connected_acknowledged\" -ne 1 ]; then exit 255; fi",
            "fi",
            "unset cmux_relay_cli cmux_relay_terminal_connected cmux_relay_terminal_connected_acknowledged cmux_relay_terminal_connected_retry",
        ]
    }

    private func effectiveSSHOptions(_ options: [String], remoteRelayPort: Int? = nil) -> [String] {
        var merged = sshOptionsWithControlSocketDefaults(options, remoteRelayPort: remoteRelayPort)
        if remoteRelayPort != nil {
            // Relay-controlled input is delivered to the local OpenSSH PTY.
            // Disable OpenSSH escape commands so a remote caller cannot turn
            // `surface.send_text`/`send_key` into `~!` local command execution,
            // suspend the SSH client, or enter its local command line.
            let resolver = SSHAgentSocketResolver()
            merged = resolver.removingOptions(named: "EscapeChar", from: merged)
            merged = resolver.removingOptions(named: "EnableEscapeCommandline", from: merged)
            merged.append("EscapeChar=none")
            merged.append("EnableEscapeCommandline=no")
        }
        if !hasSSHOptionKey(merged, key: "StrictHostKeyChecking") {
            merged.append("StrictHostKeyChecking=accept-new")
        }
        return merged
    }

    private func sshControlPathPreflightShellFunction(options: SSHCommandOptions) -> String? {
        let effectiveOptions = effectiveSSHOptions(
            options.sshOptions,
            remoteRelayPort: options.remoteRelayPort
        )
        return SSHConnectionSharingOptions().controlPathPreflightShellFunction(
            sshArguments: baseSSHArguments(options),
            destination: options.destination,
            options: effectiveOptions
        )
    }

    func buildInteractiveRemoteShellScript(
        remoteRelayPort: Int,
        shellFeatures: String,
        initialCommand: String? = nil,
        configuredRemoteCommand: String? = nil,
        terminfoSource: String? = nil,
        terminalProfile: WorkspaceRemoteTerminalProfile = .shell,
        protectsFromHangup: Bool = false
    ) -> String {
        RemoteInteractiveShellBootstrapBuilder.script(
            remoteRelayPort: remoteRelayPort,
            shellFeatures: shellFeatures,
            initialCommand: initialCommand,
            configuredRemoteCommand: configuredRemoteCommand,
            terminfoSource: terminfoSource,
            bundledZshIntegration: bundledShellIntegrationScript(named: "cmux-zsh-integration.zsh"),
            bundledBashIntegration: bundledShellIntegrationScript(named: "cmux-bash-integration.bash"),
            bundledFishIntegration: bundledShellIntegrationScript(named: "fish/config.fish"),
            terminalProfile: terminalProfile,
            protectsFromHangup: protectsFromHangup
        )
    }

    private func bundledShellIntegrationScript(named fileName: String) -> String? {
        let fileManager = FileManager.default
        var candidates: [URL] = []

        if let executableURL = resolvedExecutableURL() {
            var current = executableURL.deletingLastPathComponent().standardizedFileURL
            while true {
                if current.lastPathComponent == "Contents" {
                    candidates.append(
                        current
                            .appendingPathComponent("Resources", isDirectory: true)
                            .appendingPathComponent("shell-integration", isDirectory: true)
                            .appendingPathComponent(fileName, isDirectory: false)
                    )
                }

                let projectMarker = current.appendingPathComponent("cmux.xcodeproj/project.pbxproj", isDirectory: false)
                if fileManager.fileExists(atPath: projectMarker.path) {
                    candidates.append(
                        current
                            .appendingPathComponent("Resources", isDirectory: true)
                            .appendingPathComponent("shell-integration", isDirectory: true)
                            .appendingPathComponent(fileName, isDirectory: false)
                    )
                    break
                }

                guard let parent = parentSearchURL(for: current) else {
                    break
                }
                current = parent
            }
        }

        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(
                resourceURL
                    .appendingPathComponent("shell-integration", isDirectory: true)
                    .appendingPathComponent(fileName, isDirectory: false)
            )
        }

        for url in candidates {
            guard fileManager.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let contents = String(data: data, encoding: .utf8) else {
                continue
            }
            return contents
        }

        return nil
    }

    func buildInteractiveRemoteShellCommand(
        remoteRelayPort: Int,
        shellFeatures: String,
        initialCommand: String? = nil,
        terminfoSource: String? = nil
    ) -> String {
        let script = buildInteractiveRemoteShellScript(
            remoteRelayPort: remoteRelayPort,
            shellFeatures: shellFeatures,
            initialCommand: initialCommand,
            terminfoSource: terminfoSource
        )
        return posixShellCommand(script)
    }

    func baseSSHArguments(_ options: SSHCommandOptions, localCommandScript: String? = nil) -> [String] {
        let effectiveSSHOptions = effectiveSSHOptions(
            options.sshOptions,
            remoteRelayPort: options.remoteRelayPort
        )
        var parts: [String] = ["/usr/bin/ssh"]
        if !hasSSHOptionKey(effectiveSSHOptions, key: "ConnectTimeout") {
            parts += ["-o", "ConnectTimeout=6"]
        }
        if !hasSSHOptionKey(effectiveSSHOptions, key: "ServerAliveInterval") {
            parts += ["-o", "ServerAliveInterval=20"]
        }
        if !hasSSHOptionKey(effectiveSSHOptions, key: "ServerAliveCountMax") {
            parts += ["-o", "ServerAliveCountMax=2"]
        }
        if !hasSSHOptionKey(effectiveSSHOptions, key: "SetEnv") {
            parts += ["-o", "SetEnv COLORTERM=truecolor"]
        }
        if !hasSSHOptionKey(effectiveSSHOptions, key: "SendEnv") {
            parts += ["-o", "SendEnv TERM_PROGRAM TERM_PROGRAM_VERSION"]
        }
        if let port = options.port {
            parts += ["-p", String(port)]
        }
        if let identityFile = normalizedSSHIdentityPath(options.identityFile) {
            parts += ["-i", identityFile]
        }
        for option in effectiveSSHOptions {
            parts += ["-o", option]
        }
        if let escapedLocalCommand = openSSHLocalCommandValue(shellScript: localCommandScript) {
            parts += ["-o", "PermitLocalCommand=yes"]
            parts += ["-o", "LocalCommand=\(escapedLocalCommand)"]
        }
        return parts
    }

    private func localXtermGhosttyTerminfoSource() -> String? {
        let result = runProcess(
            executablePath: "/usr/bin/infocmp",
            arguments: ["-0", "-x", "xterm-ghostty"]
        )
        guard result.status == 0 else { return nil }
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? nil : output
    }

    private func sshOptionsWithControlSocketDefaults(
        _ options: [String],
        remoteRelayPort: Int? = nil
    ) -> [String] {
        _ = remoteRelayPort
        return SSHConnectionSharingOptions().mergingDefaults(into: options)
    }

    private func scopedGhosttyShellFeaturesValue() -> String {
        RemoteInteractiveShellBootstrapBuilder.shellFeatures()
    }

    func encodedRemoteBootstrapCommand(
        _ remoteBootstrapScript: String,
        remoteRelayPort: Int
    ) -> String {
        let encodedScript = Data(remoteBootstrapScript.utf8).base64EncodedString()
        let encodedLiteral = shellQuote(encodedScript)
        var lines = remoteBootstrapTTYCaptureLines(remoteRelayPort: remoteRelayPort, includeRelayRPC: false)
        lines += [
            "cmux_tmp=$(mktemp \"${TMPDIR:-/tmp}/cmux-ssh-bootstrap.XXXXXX\") || exit 1",
            "(printf %s \(encodedLiteral) | base64 -d 2>/dev/null || printf %s \(encodedLiteral) | base64 -D 2>/dev/null) > \"$cmux_tmp\" || { rm -f \"$cmux_tmp\"; exit 1; }",
            "chmod 700 \"$cmux_tmp\" >/dev/null 2>&1 || true",
            "/bin/sh \"$cmux_tmp\"",
            "cmux_status=$?",
            "rm -f \"$cmux_tmp\"",
            "exit $cmux_status",
        ]
        return lines.joined(separator: "\n")
    }

    /// Open an interactive cmux-managed shell on a Cloud VM. Automatic opens use
    /// cmux-tui through the app's user-space WireGuard hub. `cmux vm ssh` is a
    /// separate explicit diagnostic command.
    private func runSSHSessionList(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        let (workspaceOpt, rem0) = parseOption(commandArgs, name: "--workspace")
        let allWorkspaces = rem0.contains("--all-workspaces")
        let remaining = rem0.filter { $0 != "--all-workspaces" }
        if let unknown = remaining.first(where: { Self.isFlagToken($0) }) {
            throw CLIError(message: "ssh-session-list: unknown flag '\(unknown)'. Known flags: --workspace <workspace>, --all-workspaces")
        }
        guard remaining.isEmpty else {
            throw CLIError(message: "Usage: cmux ssh-session-list [--workspace <workspace> | --all-workspaces]")
        }
        if allWorkspaces, workspaceOpt != nil {
            throw CLIError(message: "ssh-session-list: --all-workspaces cannot be combined with --workspace")
        }

        let params = try sshSessionTargetParams(
            commandName: "ssh-session-list",
            workspaceOpt: workspaceOpt,
            allWorkspaces: allWorkspaces,
            client: client
        )

        let response = try client.sendV2(method: "workspace.remote.pty_sessions", params: params)
        let sessions = response["sessions"] as? [[String: Any]] ?? []
        let errors = response["errors"] as? [[String: Any]] ?? []
        if jsonOutput {
            print(jsonString(formatIDs(response, mode: idFormat)))
            if !errors.isEmpty {
                throw CLIError(message: sshSessionListFailureMessage())
            }
            return
        }

        if sessions.isEmpty, errors.isEmpty {
            print("No persisted SSH PTY sessions")
            return
        }
        for session in sessions {
            let sessionID = (session["session_id"] as? String) ?? "unknown"
            let workspaceLabel = debugString(session["workspace_ref"])
                ?? (debugString(session["workspace_id"])?.prefix(8).description)
                ?? "workspace:?"
            let workspaceTitle = debugString(session["workspace_title"]) ?? ""
            let effectiveCols = debugString(session["effective_cols"]) ?? "?"
            let effectiveRows = debugString(session["effective_rows"]) ?? "?"
            let scrollbackBytes = debugString(session["scrollback_bytes"]) ?? "0"
            let attachments = session["attachments"] as? [[String: Any]] ?? []
            let workspacePrefix = allWorkspaces
                ? "\(workspaceLabel)\(workspaceTitle.isEmpty ? "" : " \(workspaceTitle)") "
                : ""
            print("\(workspacePrefix)\(sessionID) attachments=\(attachments.count) size=\(effectiveCols)x\(effectiveRows) scrollback_bytes=\(scrollbackBytes)")
        }
        if !errors.isEmpty {
            throw CLIError(message: sshSessionListFailureMessage())
        }
    }

    func sshSessionListFailureMessage() -> String {
        return String(
            localized: "cli.sshSessionList.remoteStateUnavailable",
            defaultValue: "Remote PTY session state is unavailable for one or more workspaces.",
            bundle: CLIExecutableLocator.enclosingAppBundle() ?? .main
        )
    }

    private func runSSHSessionCleanup(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        let (workspaceOpt, rem0) = parseOption(commandArgs, name: "--workspace")
        let (sessionIDOpt, rem1) = parseOption(rem0, name: "--session-id")
        let closeAll = rem1.contains("--all")
        let allWorkspaces = rem1.contains("--all-workspaces")
        let remaining = rem1.filter { $0 != "--all" && $0 != "--all-workspaces" }
        if let unknown = remaining.first(where: { Self.isFlagToken($0) }) {
            throw CLIError(message: "ssh-session-cleanup: unknown flag '\(unknown)'. Known flags: --workspace <workspace>, --session-id <id>, --all, --all-workspaces")
        }
        guard remaining.isEmpty else {
            throw CLIError(message: "Usage: cmux ssh-session-cleanup [--workspace <workspace> | --all-workspaces] (--session-id <id> | --all)")
        }
        if closeAll == (sessionIDOpt != nil) {
            throw CLIError(message: "ssh-session-cleanup requires exactly one of --session-id <id> or --all")
        }
        if allWorkspaces, workspaceOpt != nil {
            throw CLIError(message: "ssh-session-cleanup: --all-workspaces cannot be combined with --workspace")
        }

        let baseParams = try sshSessionTargetParams(
            commandName: "ssh-session-cleanup",
            workspaceOpt: workspaceOpt,
            allWorkspaces: allWorkspaces,
            client: client
        )

        var closed: [String] = []
        var closedSet = Set<String>()
        let recordClosedSession: (String, String?) -> Void = { sessionID, workspaceID in
            let workspaceKey = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dedupeKey = "\(workspaceKey.count):\(workspaceKey)\u{0}\(sessionID)"
            if closedSet.insert(dedupeKey).inserted {
                closed.append(sessionID)
            }
        }
        var errors: [[String: Any]] = []
        if closeAll {
            let listResponse = try client.sendV2(method: "workspace.remote.pty_sessions", params: baseParams)
            errors.append(contentsOf: sshSessionCleanupListErrors(listResponse["errors"] as? [[String: Any]] ?? []))
            let sessions = listResponse["sessions"] as? [[String: Any]] ?? []
            for session in sessions {
                guard let sessionID = trimmedDebugString(session["session_id"]) else {
                    errors.append(sshSessionCleanupMissingSessionIDError(session: session))
                    continue
                }
                guard let workspaceID = trimmedDebugString(session["workspace_id"])
                    ?? trimmedDebugString(baseParams["workspace_id"]) else {
                    errors.append(sshSessionCleanupMissingWorkspaceError(sessionID: sessionID, session: session))
                    continue
                }
                let params: [String: Any] = [
                    "workspace_id": workspaceID,
                    "session_id": sessionID,
                ]
                do {
                    _ = try client.sendV2(method: "workspace.remote.pty_close", params: params)
                    recordClosedSession(sessionID, workspaceID)
                } catch {
                    errors.append([
                        "session_id": sessionID,
                        "workspace_id": params["workspace_id"] ?? NSNull(),
                        "error": self.userFacingRemotePTYErrorMessage(error),
                    ])
                }
            }
        } else if let sessionID = sessionIDOpt?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sessionID.isEmpty {
            if allWorkspaces {
                let listResponse = try client.sendV2(method: "workspace.remote.pty_sessions", params: baseParams)
                errors.append(contentsOf: sshSessionCleanupListErrors(
                    listResponse["errors"] as? [[String: Any]] ?? [],
                    sessionID: sessionID
                ))
                let sessions = (listResponse["sessions"] as? [[String: Any]] ?? []).filter {
                    trimmedDebugString($0["session_id"]) == sessionID
                }
                if sessions.isEmpty {
                    errors.append([
                        "session_id": sessionID,
                        "workspace_id": NSNull(),
                        "error": "persistent SSH PTY session is no longer running",
                    ])
                }
                for session in sessions {
                    guard let workspaceID = trimmedDebugString(session["workspace_id"]) else {
                        errors.append(sshSessionCleanupMissingWorkspaceError(sessionID: sessionID, session: session))
                        continue
                    }
                    do {
                        _ = try client.sendV2(method: "workspace.remote.pty_close", params: [
                            "workspace_id": workspaceID,
                            "session_id": sessionID,
                        ])
                        recordClosedSession(sessionID, workspaceID)
                    } catch {
                        errors.append([
                            "session_id": sessionID,
                            "workspace_id": workspaceID,
                            "error": self.userFacingRemotePTYErrorMessage(error),
                        ])
                    }
                }
            } else {
                var params = baseParams
                params["session_id"] = sessionID
                _ = try client.sendV2(method: "workspace.remote.pty_close", params: params)
                recordClosedSession(sessionID, trimmedDebugString(params["workspace_id"]))
            }
        } else {
            throw CLIError(message: "ssh-session-cleanup: --session-id requires a value")
        }

        let payload: [String: Any] = [
            "closed": closed,
            "count": closed.count,
            "errors": errors,
        ]
        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
            if !errors.isEmpty {
                throw CLIError(message: sshSessionCleanupFailureMessage(errors))
            }
        } else if !errors.isEmpty {
            if !closed.isEmpty {
                print("Closed \(closed.count) persisted SSH PTY session\(closed.count == 1 ? "" : "s")")
            }
            throw CLIError(message: sshSessionCleanupFailureMessage(errors))
        } else if closed.isEmpty {
            print("No persisted SSH PTY sessions closed")
        } else {
            print("Closed \(closed.count) persisted SSH PTY session\(closed.count == 1 ? "" : "s")")
        }
    }

    private func sshSessionCleanupMissingWorkspaceError(sessionID: String, session: [String: Any]) -> [String: Any] {
        var error: [String: Any] = [
            "session_id": sessionID,
            "workspace_id": NSNull(),
            "error": "missing workspace_id in SSH PTY session list response",
        ]
        if let workspaceRef = trimmedDebugString(session["workspace_ref"]) {
            error["workspace_ref"] = workspaceRef
        }
        return error
    }

    private func sshSessionCleanupMissingSessionIDError(session: [String: Any]) -> [String: Any] {
        var error: [String: Any] = [
            "session_id": "unknown",
            "workspace_id": trimmedDebugString(session["workspace_id"]) ?? NSNull(),
            "error": "missing session_id in SSH PTY session list response",
        ]
        if let workspaceRef = trimmedDebugString(session["workspace_ref"]) {
            error["workspace_ref"] = workspaceRef
        }
        return error
    }

    private func sshSessionCleanupListErrors(_ listErrors: [[String: Any]], sessionID: String? = nil) -> [[String: Any]] {
        listErrors.map { error in
            let workspaceValue: Any
            if let workspace = debugString(error["workspace_ref"]) ?? debugString(error["workspace_id"]) {
                workspaceValue = workspace
            } else {
                workspaceValue = NSNull()
            }
            let payload: [String: Any] = [
                "session_id": sessionID ?? debugString(error["session_id"]) ?? "workspace-query",
                "workspace_id": workspaceValue,
                "error": userFacingRemotePTYErrorMessage(error["error"]),
            ]
            return payload
        }
    }

    private func sshSessionCleanupFailureMessage(_ errors: [[String: Any]]) -> String {
        let count = errors.count
        let summary = "ssh-session-cleanup failed for \(count) persisted SSH PTY session\(count == 1 ? "" : "s")"
        let details = errors.map { error in
            let sessionID = debugString(error["session_id"]) ?? "unknown"
            let workspaceID = (debugString(error["workspace_ref"]) ?? debugString(error["workspace_id"]))
                .map { " workspace=\($0)" } ?? ""
            let message = userFacingRemotePTYErrorMessage(error["error"])
            return "- \(sessionID)\(workspaceID): \(message)"
        }
        return ([summary] + details).joined(separator: "\n")
    }

    private func runSSHSessionAttach(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        let (workspaceOpt, rem0) = parseOption(commandArgs, name: "--workspace")
        let (sessionIDOpt, rem1) = parseOption(rem0, name: "--session-id")
        let (paneOpt, rem2) = parseOption(rem1, name: "--pane")
        let (surfaceOpt, rem3) = parseOption(rem2, name: "--surface")
        let (splitOpt, rem4) = parseOption(rem3, name: "--split")
        let (focusOpt, remaining) = parseOption(rem4, name: "--focus")
        if let unknown = remaining.first(where: { Self.isFlagToken($0) }) {
            throw CLIError(message: "ssh-session-attach: unknown flag '\(unknown)'. Known flags: --workspace <workspace>, --session-id <id>, --pane <pane>, --surface <surface>, --split <direction>, --focus <true|false>")
        }
        guard remaining.isEmpty else {
            throw CLIError(message: "Usage: cmux ssh-session-attach --session-id <id> [--workspace <workspace>] [--pane <pane> | --split <left|right|up|down> [--surface <surface>]]")
        }
        guard let sessionID = sessionIDOpt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty else {
            throw CLIError(message: "ssh-session-attach requires --session-id <id>")
        }
        if workspaceOpt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { throw CLIError(message: String(localized: "cli.error.sshSessionAttachWorkspaceRequiresValue", defaultValue: "ssh-session-attach: --workspace requires a value")) }
        if paneOpt != nil, splitOpt != nil {
            throw CLIError(message: "ssh-session-attach: --pane cannot be combined with --split")
        }

        // Ownership is resolved by the control socket before any surface
        // mutation. The CLI only forwards the explicit workspace selector and
        // consumes the authoritative workspace returned by that read.
        let requestedWorkspaceID = try normalizeWorkspaceHandle(workspaceOpt, client: client)
        var resolutionParams: [String: Any] = ["session_id": sessionID]
        if let requestedWorkspaceID {
            resolutionParams["workspace_id"] = requestedWorkspaceID
        }
        let resolution = try client.sendV2(
            method: "surface.ssh_session_attach.resolve",
            params: resolutionParams
        )
        guard let workspaceID = Self.normalizedEnvValue(resolution["workspace_id"] as? String) else {
            throw CLIError(message: "ssh-session-attach: control socket returned no owning workspace")
        }
        let workspaceRef = Self.normalizedEnvValue(resolution["workspace_ref"] as? String)

        if resolution["backend"] as? String == "cmux-tui", let resource = resolution["resource"] as? String {
            var projection: [String: Any] = ["resource": resource, "workspace_id": workspaceID]
            try applyFocusOption(focusOpt, defaultValue: true, to: &projection)
            if let paneOpt { projection["pane_id"] = paneOpt }
            if let splitOpt { projection["direction"] = splitOpt; projection["placement"] = "split" }
            if let surfaceOpt { projection["surface_id"] = surfaceOpt }
            let payload = try client.sendV2(method: "surface.project", params: projection, responseTimeout: 180)
            printV2Payload(payload, jsonOutput: jsonOutput, idFormat: idFormat,
                           fallbackText: v2CreationSummary(payload, idFormat: idFormat, kinds: ["workspace", "surface"]))
            return
        }

        let initialCommand = sshSessionAttachStartupCommand(sessionID: sessionID)
        var params: [String: Any] = [
            "initial_command": initialCommand,
            "remote_pty_session_id": sessionID,
            "workspace_id": workspaceID,
        ]
        try applyFocusOption(focusOpt, defaultValue: true, to: &params)

        let payload: [String: Any]
        if let split = splitOpt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !split.isEmpty {
            params["direction"] = split
            let inheritedSurfaceAnchor: String? = {
                guard surfaceOpt == nil, workspaceOpt == nil,
                      let callerWorkspaceID = Self.normalizedEnvValue(
                          ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"]
                      ),
                      handlesMatch(callerWorkspaceID, workspaceID) ||
                          (workspaceRef.map { handlesMatch(callerWorkspaceID, $0) } ?? false) else {
                    return nil
                }
                return ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"]
            }()
            let surfaceID = try normalizeSurfaceHandle(
                surfaceOpt ?? inheritedSurfaceAnchor,
                client: client,
                workspaceHandle: workspaceID
            )
            if let surfaceID {
                params["surface_id"] = surfaceID
            }
            payload = try client.sendV2(method: "surface.split", params: params)
        } else {
            let paneID = try normalizePaneHandle(paneOpt, client: client, workspaceHandle: workspaceID)
            if let paneID {
                params["pane_id"] = paneID
            }
            payload = try client.sendV2(method: "surface.create", params: params)
        }

        var output = payload
        output["session_id"] = sessionID
        printV2Payload(
            output,
            jsonOutput: jsonOutput,
            idFormat: idFormat,
            fallbackText: v2CreationSummary(output, idFormat: idFormat, kinds: ["surface", "pane", "workspace"])
        )
    }

    private func sshSessionAttachStartupCommand(sessionID: String) -> String {
        let quotedSessionID = shellQuote(sessionID)
        let currentExecutable = shellQuote(resolvedExecutableURL()?.path ?? (args.first ?? "cmux"))
        let attachCommand = "\"$cmux_ssh_attach_cli\" --socket \"$CMUX_SOCKET_PATH\" ssh-pty-attach --wait --require-existing --workspace \"$CMUX_WORKSPACE_ID\" --session-id \(quotedSessionID) --lifecycle-id \"$cmux_ssh_attach_lifecycle_id\" --attachment-id \"${CMUX_SURFACE_ID:-}\""
        let script = ([
            "cmux_ssh_attach_cli=\"${CMUX_BUNDLED_CLI_PATH:-}\"",
            "if [ -z \"$cmux_ssh_attach_cli\" ] || [ ! -x \"$cmux_ssh_attach_cli\" ]; then cmux_ssh_attach_cli=\(currentExecutable); fi",
            "if [ -z \"$cmux_ssh_attach_cli\" ] || [ ! -x \"$cmux_ssh_attach_cli\" ]; then cmux_ssh_attach_cli=\"$(command -v cmux 2>/dev/null || true)\"; fi",
            "if [ -z \"$cmux_ssh_attach_cli\" ]; then printf '%s\\n' '[cmux] bundled CLI not found for SSH PTY attach.' >&2; exit 127; fi",
            "if [ -z \"${CMUX_SOCKET_PATH:-}\" ]; then printf '%s\\n' '[cmux] required configuration missing for SSH PTY attach.' >&2; exit 1; fi",
            "if [ -z \"${CMUX_WORKSPACE_ID:-}\" ]; then printf '%s\\n' '[cmux] required workspace context missing for SSH PTY attach.' >&2; exit 1; fi",
            "cmux_ssh_attach_register_attempt() { cmux_ssh_attach_launch_payload=\"{\\\"workspace_id\\\":\\\"$CMUX_WORKSPACE_ID\\\",\\\"surface_id\\\":\\\"${CMUX_SURFACE_ID:-}\\\",\\\"terminal_lifecycle_id\\\":\\\"${CMUX_TERMINAL_LIFECYCLE_ID:-}\\\",\\\"attempt_id\\\":\\\"$CMUX_SSH_ATTEMPT_ID\\\"}\"; CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC=2 \"$cmux_ssh_attach_cli\" --socket \"$CMUX_SOCKET_PATH\" rpc workspace.remote.terminal_session_launching \"$cmux_ssh_attach_launch_payload\" >/dev/null 2>&1; }",
        ] + SSHPTYAttachRetryScriptBuilder().launchRegistrationRetryLines(functionPrefix: "cmux_ssh_attach") + [
            "cmux_ssh_attach_attempt() { cmux_ssh_attach_begin_attempt || return \"$?\"; \(attachCommand); }",
            "cmux_ssh_attach_lifecycle_id=$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]') || exit 1",
            "cmux_ssh_attach_lifecycle_ended=0",
            "cmux_ssh_attach_lifecycle_end() { if [ \"$cmux_ssh_attach_lifecycle_ended\" = 1 ]; then return; fi; cmux_ssh_attach_lifecycle_ended=1; \"$cmux_ssh_attach_cli\" --socket \"$CMUX_SOCKET_PATH\" ssh-session-end --lifecycle-only --workspace \"$CMUX_WORKSPACE_ID\" --surface \"${CMUX_SURFACE_ID:-}\" --terminal-lifecycle-id \"${CMUX_TERMINAL_LIFECYCLE_ID:-}\" --session-id \(quotedSessionID) --lifecycle-id \"$cmux_ssh_attach_lifecycle_id\" >/dev/null 2>&1 || true; }",
            "cmux_ssh_attach_signal_exit() { cmux_ssh_attach_signal_status=\"$1\"; cmux_ssh_attach_signal_name=\"$2\"; if [ -n \"${cmux_ssh_attach_backoff_pid:-}\" ]; then /bin/kill -TERM \"$cmux_ssh_attach_backoff_pid\" >/dev/null 2>&1 || true; wait \"$cmux_ssh_attach_backoff_pid\" 2>/dev/null || true; cmux_ssh_attach_backoff_pid=; elif [ \"${cmux_ssh_attach_backoff_launching:-0}\" = 1 ]; then cmux_ssh_attach_pending_signal=\"$cmux_ssh_attach_signal_status\"; cmux_ssh_attach_pending_signal_name=\"$cmux_ssh_attach_signal_name\"; return; fi; cmux_ssh_attach_restore_terminal; trap - EXIT HUP INT TERM; cmux_ssh_attach_lifecycle_end; exit \"$cmux_ssh_attach_signal_status\"; }",
            "trap 'cmux_ssh_attach_lifecycle_end' EXIT",
            "trap 'cmux_ssh_attach_signal_exit 129 HUP' HUP",
            "trap 'cmux_ssh_attach_signal_exit 130 INT' INT",
            "trap 'cmux_ssh_attach_signal_exit 143 TERM' TERM",
        ] + sshPTYAttachRetryLoopLines(command: "cmux_ssh_attach_attempt")).joined(separator: "\n")
        return "/bin/sh -c \(shellQuote(script))"
    }

    private func sshPTYAttachRetryLoopLines(command: String) -> [String] {
        SSHPTYAttachRetryScriptBuilder().lines(command: command, reauthenticates: false)
    }

    private func sshSessionTargetParams(
        commandName: String,
        workspaceOpt: String?,
        allWorkspaces: Bool,
        client: SocketClient
    ) throws -> [String: Any] {
        if allWorkspaces {
            return ["all_workspaces": true]
        }
        let workspaceRaw = workspaceOpt ?? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"]
        guard let workspaceRaw,
              !workspaceRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [:]
        }
        guard let workspaceId = try normalizeWorkspaceHandle(workspaceRaw, client: client) else {
            throw CLIError(message: "\(commandName): workspace not found")
        }
        return ["workspace_id": workspaceId]
    }

    private func runSSHPTYAttach(commandArgs: [String], client: SocketClient, explicitPassword: String?) throws {
        let (workspaceOpt, rem0) = parseOption(commandArgs, name: "--workspace")
        let (sessionIDOpt, rem1) = parseOption(rem0, name: "--session-id")
        let (lifecycleIDOpt, rem2) = parseOption(rem1, name: "--lifecycle-id")
        let (attachmentIDOpt, rem3) = parseOption(rem2, name: "--attachment-id")
        let (commandB64Opt, rem4) = parseOption(rem3, name: "--command-b64")
        let waitForReady = rem4.contains("--wait")
        let requireExisting = rem4.contains("--require-existing")
        let remaining = rem4.filter { $0 != "--wait" && $0 != "--require-existing" }
        if let unknown = remaining.first(where: { Self.isFlagToken($0) }) {
            throw CLIError(message: "ssh-pty-attach: unknown flag '\(unknown)'")
        }
        guard remaining.isEmpty,
              let lifecycleID = lifecycleIDOpt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !lifecycleID.isEmpty else {
            throw CLIError(message: "Usage: cmux ssh-pty-attach --workspace <workspace> --session-id <id> [--attachment-id <id>] [--command-b64 <base64>] [--require-existing]")
        }
        let workspaceRaw = workspaceOpt ?? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"]
        guard let workspaceRaw,
              let workspaceId = try normalizeWorkspaceHandle(workspaceRaw, client: client),
              !workspaceId.isEmpty else {
            throw CLIError(message: "ssh-pty-attach requires --workspace or CMUX_WORKSPACE_ID")
        }
        guard let sessionID = sessionIDOpt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty else {
            throw CLIError(message: "ssh-pty-attach requires --session-id <id>")
        }
        let suppressReplay = Self.normalizedEnvValue(
            ProcessInfo.processInfo.environment["CMUX_SSH_PTY_ATTACH_SUPPRESS_REPLAY"]
        ) == "1" && requireExisting
        let replayState = SSHPTYAttachReplayState(
            sessionID: sessionID,
            lifecycleID: lifecycleID
        )
        let previousReplaySnapshot = suppressReplay ? replayState.loadSnapshot() : nil
        let environmentSurfaceID = Self.normalizedEnvValue(ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"])
        let explicitAttachmentID = Self.normalizedEnvValue(attachmentIDOpt)
        let surfaceID = environmentSurfaceID ?? (explicitAttachmentID.flatMap { UUID(uuidString: $0) == nil ? nil : $0 })
        let attachmentID = explicitAttachmentID ?? environmentSurfaceID ?? UUID().uuidString.lowercased()
        let command: String? = try commandB64Opt.flatMap { encoded in
            guard let data = Data(base64Encoded: encoded),
                  let decoded = String(data: data, encoding: .utf8) else {
                throw CLIError(message: "ssh-pty-attach: --command-b64 must be valid UTF-8 base64")
            }
            return Self.applyingSSHPTYAttachBootstrapSubstitutions(to: decoded, workspaceID: workspaceId)
        }
        var bridgeReachedReady = false
        var sessionLostWillRespawn = false
        var wrapperWillRetrySameSurface = false
        var preserveLifecycleForRecovery = false
        var noProgressRetryExhausted = false
        var reconciliationConfirmedSessionEnded = false
        var attachFinished = false
        var attachmentToken = ""
        var readinessDelivery: Task<Void, Never>?
        func reconcileBridgeEnd(
            intentionalOnly: Bool,
            sessionRunningExitCode: SSHPTYAttachExitCode = .bridgeClosedSessionRunning,
            reconciliationUnavailableExitCode: SSHPTYAttachExitCode = .retryableTransient
        ) throws -> Bool {
            do {
                return try reconcileSSHPTYBridgeEnd(
                    client: client, workspaceId: workspaceId, surfaceID: surfaceID,
                    sessionID: sessionID,
                    lifecycleID: lifecycleID,
                    reconciliationConfirmedSessionEnded: &reconciliationConfirmedSessionEnded,
                    intentionalOnly: intentionalOnly,
                    sessionRunningExitCode: sessionRunningExitCode,
                    reconciliationUnavailableExitCode: reconciliationUnavailableExitCode
                )
            } catch let error as CLIError {
                if reconciliationConfirmedSessionEnded {
                    preserveLifecycleForRecovery = false
                    wrapperWillRetrySameSurface = false
                }
                if let exitCode = SSHPTYAttachExitCode(rawValue: error.exitCode) {
                    if exitCode == .bridgeClosedSessionRunning || exitCode == .retryableTransient {
                        preserveLifecycleForRecovery = true
                    }
                    if sshPTYAttachWrapperWillRetry(exitCode) {
                        wrapperWillRetrySameSurface = true
                    } else if exitCode == .bridgeClosedWithoutProgress {
                        noProgressRetryExhausted = true
                    }
                }
                throw error
            }
        }
        defer {
            readinessDelivery?.cancel()
            if !attachFinished {
                cleanupFailedSSHPTYAttach(
                    client: client,
                    workspaceId: workspaceId,
                    surfaceID: surfaceID,
                    sessionID: sessionID,
                    lifecycleID: lifecycleID,
                    attachmentID: attachmentID,
                    attachmentToken: attachmentToken,
                    retireLifecycle: reconciliationConfirmedSessionEnded
                        || (!sessionLostWillRespawn
                            && !wrapperWillRetrySameSurface
                            && !preserveLifecycleForRecovery),
                    clearLocalSurface: reconciliationConfirmedSessionEnded
                        || ((!bridgeReachedReady || noProgressRetryExhausted)
                            && !sessionLostWillRespawn
                            && !wrapperWillRetrySameSurface
                            && !preserveLifecycleForRecovery)
                )
            }
        }

        let isTerminalInput = isatty(STDIN_FILENO) == 1
        let filtersReconnectInput = requireExisting && command == nil && isTerminalInput
        // Capture once. Admission and network setup must not mutate this snapshot.
        let terminalInputMode = isTerminalInput ? SSHPTYTerminalInputMode(fileDescriptor: STDIN_FILENO) : nil
        var signalMonitor: SSHPTYAttachSignalMonitor?
        var discardDisconnectedInput = filtersReconnectInput
        defer {
            if let terminalInputMode,
               !terminalInputMode.restore(flushInput: discardDisconnectedInput) {
                cliDebugLog("ssh.pty.attach.terminal.restore_failed")
            }
            signalMonitor?.cancel()
        }

        let bridge: [String: Any]
        do {
            var bridgeParams = sshPTYBridgeParams(
                workspaceId: workspaceId,
                surfaceID: surfaceID,
                sessionID: sessionID,
                lifecycleID: lifecycleID,
                attachmentID: attachmentID,
                command: command,
                requireExisting: requireExisting
            )
            if waitForReady {
                bridgeParams["wait_for_ready"] = true
            }
            bridge = try client.sendV2(
                method: "workspace.remote.pty_bridge",
                params: bridgeParams,
                responseTimeout: waitForReady ? 185 : nil
            )
        } catch {
            let exitCode = sshPTYBridgeEstablishmentExitCode(error)
            // A parked session may still own a running remote PTY: keep it for Reconnect.
            if sshPTYBridgeErrorIsParkedSession(error) { preserveLifecycleForRecovery = true }
            let closedGeneration = (error as? CLIError)?.v2Code == "pty_lifecycle_closed"
            if !closedGeneration, sshPTYAttachWrapperWillRetry(exitCode) {
                wrapperWillRetrySameSurface = true
            }
            if closedGeneration {
                if try reconcileBridgeEnd(intentionalOnly: true) {
                    attachFinished = true
                    return
                }
                preserveLifecycleForRecovery = true
                let recoveryExitCode = SSHPTYAttachExitCode.retryableTransient
                if sshPTYAttachWrapperWillRetry(recoveryExitCode) {
                    wrapperWillRetrySameSurface = true
                }
                throw CLIError(
                    message: "ssh-pty-attach: \(userFacingRemotePTYErrorMessage(error))",
                    exitCode: recoveryExitCode
                )
            }
            if exitCode.isWrapperRetryable {
                if try reconcileBridgeEnd(intentionalOnly: true) {
                    attachFinished = true
                    return
                }
            }
            if requireExisting && exitCode == .sessionNotFound {
                // Match the bridge-status path below: keep surface tracking intact before respawn.
                sessionLostWillRespawn = true
            }
            throw CLIError(
                message: "ssh-pty-attach: \(userFacingRemotePTYErrorMessage(error))",
                exitCode: exitCode
            )
        }
        // After endpoint establishment, only remote reconciliation can retire the lifecycle.
        preserveLifecycleForRecovery = true
        do {
            try validateSSHPTYDaemonVersion(
                bridge["daemon_version"] as? String,
                clientVersion: remoteDaemonVersionString(from: resolvedVersionInfo())
            )
        } catch {
            discardDisconnectedInput = false
            throw error
        }
        if isTerminalInput, terminalInputMode == nil { throw sshPTYTerminalModeError() }
        var connectedFD: Int32?
        var bridgeHandshakeSize = Self.currentCLITerminalSize()
        var bridgeReadyUptime: TimeInterval = 0
        var bridgeReplayBytes = 0
        do {
            let host = (bridge["host"] as? String) ?? "127.0.0.1"
            guard let port = cliStrictInt(bridge["port"]), port > 0, port <= 65535 else {
                throw CLIError(message: "ssh-pty-attach: bridge did not return a valid port")
            }
            guard let token = bridge["token"] as? String, !token.isEmpty else {
                throw CLIError(message: "ssh-pty-attach: bridge did not return a token")
            }

            connectedFD = try connectLoopbackTCP(host: host, port: port)
            let fd = connectedFD!
            signalMonitor = try SSHPTYAttachSignalMonitor(bridgeFD: fd)
            if filtersReconnectInput, terminalInputMode?.beginDisconnected() != true {
                throw sshPTYTerminalModeError()
            }
            let size = Self.currentCLITerminalSize()
            bridgeHandshakeSize = size
            var handshakeData = try JSONSerialization.data(withJSONObject: [
                "token": token,
                "cols": size.cols,
                "rows": size.rows,
                "client_pid": Int(getpid()),
            ], options: [])
            handshakeData.append(0x0A)
            try Self.writeAll(fd: fd, data: handshakeData)
            let ready = try readSSHPTYBridgeReady(fd: fd)
            attachmentToken = ready.attachmentToken
            bridgeReplayBytes = ready.replayBytes
            bridgeReachedReady = true
            bridgeReadyUptime = ProcessInfo.processInfo.systemUptime
            if let surfaceID,
               let terminalLifecycleID = Self.normalizedEnvValue(
                   ProcessInfo.processInfo.environment["CMUX_TERMINAL_LIFECYCLE_ID"]
               ),
               let attemptID = Self.normalizedEnvValue(
                   ProcessInfo.processInfo.environment["CMUX_SSH_ATTEMPT_ID"]
               ) {
                let readinessParams: [String: String] = [
                    "workspace_id": workspaceId,
                    "surface_id": surfaceID,
                    "session_id": sessionID,
                    "lifecycle_id": lifecycleID,
                    "terminal_lifecycle_id": terminalLifecycleID,
                    "attempt_id": attemptID,
                ]
                readinessDelivery = reportSSHPTYTerminalConnected(
                    socketPath: client.socketPath,
                    explicitPassword: explicitPassword,
                    params: readinessParams
                )
            }
        } catch {
            if let connectedFD { Darwin.close(connectedFD) }
            try checkSSHPTYCancellation(signalMonitor)
            let sessionNotFound = requireExisting &&
                (error as? CLIError)?.exitCode == SSHPTYAttachExitCode.sessionNotFound.rawValue
            if sessionNotFound {
                sessionLostWillRespawn = true
            }
            let preReadyExitCode = (error as? CLIError)
                .flatMap { SSHPTYAttachExitCode(rawValue: $0.exitCode) }
            let preReadyRetryable = preReadyExitCode?.isWrapperRetryable == true
            if let preReadyExitCode,
               sshPTYAttachWrapperWillRetry(preReadyExitCode) {
                wrapperWillRetrySameSurface = true
            }
            if !sessionNotFound, preReadyRetryable,
               try reconcileBridgeEnd(intentionalOnly: true) {
                attachFinished = true
                return
            }
            throw error
        }
        let fd = connectedFD!
        defer { Darwin.close(fd) }

        let outputWriter = try SSHPTYOutputWriter(fileDescriptor: STDOUT_FILENO)
        // Fresh output may contain live terminal queries, so raw mode precedes it.
        // A reconnect keeps signal keys live until its historical replay is drained.
        if isTerminalInput, !filtersReconnectInput, terminalInputMode?.beginForwarding() != true {
            throw sshPTYTerminalModeError()
        }
        let resizeMonitor = SSHPTYResizeMonitor(
            socketPath: client.socketPath,
            explicitPassword: explicitPassword,
            workspaceId: workspaceId,
            surfaceID: surfaceID,
            sessionID: sessionID,
            attachmentID: attachmentID,
            attachmentToken: attachmentToken,
            initialSize: bridgeHandshakeSize
        )
        defer { resizeMonitor.cancel() }

        // Reconcile the remote PTY size once now that the SIGWINCH source is
        // armed. The handshake captured the terminal size before the source
        // existed; any SIGWINCH that arrived in that window was delivered with
        // SIGWINCH's default disposition (ignore) and lost, with no later
        // correction.
        resizeMonitor.requestCurrentResize()

        var reconnectInputFilterControl: SSHPTYAttachReconnectInputFilterControl?
        var inputPumpStarted = false
        var reconnectInputFilterStopRequested = false
        let suppressReplayBytes: Int?
        let expectedReplayFingerprint: UInt64?
        if suppressReplay {
            if let previousReplaySnapshot {
                if let fingerprint = previousReplaySnapshot.fingerprint {
                    // The daemon appends detached output to the replay
                    // snapshot. Only suppress a prefix whose length was fully
                    // delivered by the prior attach. The fingerprint confirms
                    // that the prefix survived bounded-scrollback rollover
                    // before hiding it.
                    suppressReplayBytes = previousReplaySnapshot.replayBytes <= bridgeReplayBytes
                        ? previousReplaySnapshot.replayBytes
                        : 0
                    expectedReplayFingerprint = fingerprint
                } else {
                    // A v1 state file has no content identity. Forward the
                    // replacement snapshot rather than risk dropping output
                    // after a bounded-scrollback rollover.
                    suppressReplayBytes = 0
                    expectedReplayFingerprint = nil
                }
            } else {
                // No verified prior delivery. This covers both a first attach
                // and a failed state read, so forward the snapshot rather than
                // discard output the user has not seen.
                suppressReplayBytes = 0
                expectedReplayFingerprint = nil
            }
        } else {
            suppressReplayBytes = 0
            expectedReplayFingerprint = nil
        }
        // A persistent reattach's initial bytes are historical remote PTY
        // output. Strip terminal queries before Ghostty parses them; otherwise
        // its replies can arrive after the reconnect stdin filter hands off to
        // live input and land in the remote shell.
        let filtersReplayOutput = requireExisting && command == nil
        var replayOutput = SSHPTYAttachReplayOutputStream(
            progress: SSHPTYAttachOutputProgress(
                replayBytes: bridgeReplayBytes,
                suppressReplayBytes: suppressReplayBytes,
                expectedReplayFingerprint: expectedReplayFingerprint
            ),
            queryFilterReplayBytes: filtersReplayOutput ? bridgeReplayBytes : 0
        )
        var replayStateStored = bridgeReplayBytes == 0
        if replayStateStored {
            replayState.storeSnapshot(
                replayBytes: bridgeReplayBytes,
                fingerprint: replayOutput.progress.completedReplayFingerprint ??
                    SSHPTYAttachOutputProgress.fingerprint(of: Data())
            )
        }
        func writeTerminalOutput(_ output: Data) throws {
            if !output.isEmpty,
               !outputWriter.write(output, cancellation: signalMonitor!) {
                // Local output failure unwinds termios while preserving the remote PTY.
                preserveLifecycleForRecovery = true
                try checkSSHPTYCancellation(signalMonitor)
                throw CLIError(message: "", exitCode: 0)
            }
        }
        defer {
            try? writeTerminalOutput(replayOutput.finish(
                discardingPendingReplay: sshPTYAttachWrapperRetryPending()
            ))
        }
        func startInputForwardingAfterReplay() throws {
            guard !inputPumpStarted, replayOutput.progress.replayBytesRemaining == 0 else { return }
            if filtersReconnectInput, terminalInputMode?.beginForwarding() != true {
                throw sshPTYTerminalModeError()
            }
            do {
                reconnectInputFilterControl = try SSHPTYAttachReconnectInputFilter.startStdinPump(
                    fd: fd,
                    filterEnabled: filtersReconnectInput,
                    beforeForwardingInput: { [resizeMonitor] in
                        await resizeMonitor.resizeBeforeInputIfNeeded()
                    }
                )
                inputPumpStarted = true
            } catch {
                throw CLIError(message: "ssh-pty-attach: bridge write failed")
            }
        }
        func storeReplayStateIfComplete() {
            guard !replayStateStored, replayOutput.progress.replayBytesRemaining == 0 else { return }
            replayState.storeSnapshot(
                replayBytes: replayOutput.progress.deliveredReplayBytes,
                fingerprint: replayOutput.progress.completedReplayFingerprint ??
                    SSHPTYAttachOutputProgress.fingerprint(of: Data())
            )
            replayStateStored = true
        }
        // The replay length is declared by the remote peer. Bound the replay
        // phase so a peer that declares more than it sends cannot hold input
        // forwarding off indefinitely.
        var replayDeadline = SSHPTYAttachReplayDeadline(startedAt: bridgeReadyUptime)
        func endStalledReplay() throws {
            // Same retry decision as the deferred finish: ending the replay
            // clears the prefix candidate that finish would otherwise drop.
            try writeTerminalOutput(replayOutput.endStalledReplay(
                discardingPendingReplay: sshPTYAttachWrapperRetryPending()
            ))
            storeReplayStateIfComplete()
            try startInputForwardingAfterReplay()
        }
        try startInputForwardingAfterReplay()
        func finishBridgeClosedNormally() throws {
            resizeMonitor.cancel()
            readinessDelivery?.cancel()
            _ = try reconcileBridgeEnd(
                intentionalOnly: false,
                sessionRunningExitCode: sshPTYAttachBridgeClosedExitCode(
                    receivedLiveOutput: replayOutput.progress.receivedLiveOutput,
                    readyUptime: bridgeReadyUptime
                ),
                reconciliationUnavailableExitCode: .bridgeClosedSessionRunning
            )
            attachFinished = true
        }

        var outputBuffer = [UInt8](repeating: 0, count: 32768)
        while true {
            if !inputPumpStarted, replayOutput.progress.replayBytesRemaining > 0 {
                let wait = replayDeadline.remainingWait(at: ProcessInfo.processInfo.systemUptime)
                var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = wait > 0 ? poll(&pollFD, 1, Int32(min(wait * 1000, 60_000).rounded(.up))) : 0
                try checkSSHPTYCancellation(signalMonitor)
                if ready == 0 {
                    if replayDeadline.remainingWait(at: ProcessInfo.processInfo.systemUptime) == 0 {
                        try endStalledReplay()
                    }
                    continue
                }
                // Other poll failures fall through so read reports them.
                if ready < 0, errno == EINTR { continue }
            }
            let count = Darwin.read(fd, &outputBuffer, outputBuffer.count)
            try checkSSHPTYCancellation(signalMonitor)
            if count > 0 {
                replayDeadline.recordOutput(at: ProcessInfo.processInfo.systemUptime)
                let output = replayOutput.terminalOutput(
                    from: Data(outputBuffer.prefix(count)),
                    suppressingReplay: suppressReplay
                )
                if !output.isEmpty {
                    if inputPumpStarted {
                        reconnectInputFilterControl?.stopFilteringBeforeFirstOutput(unlessAlreadyRequested: &reconnectInputFilterStopRequested)
                    }
                    try writeTerminalOutput(output)
                }
                storeReplayStateIfComplete()
                try startInputForwardingAfterReplay()
            } else if count == 0 {
                try finishBridgeClosedNormally()
                return
            } else if errno != EINTR {
                if sshPTYBridgeReadErrorIsEOF(errno) {
                    try finishBridgeClosedNormally()
                    return
                }
                throw CLIError(message: "ssh-pty-attach: bridge read failed")
            }
        }
    }

    /// Reports bridge readiness on disposable sockets independently of terminal
    /// forwarding. The caller owns the returned delivery task and cancels it
    /// when the bridge ends, so transient local backpressure cannot orphan work.
    private func reportSSHPTYTerminalConnected(
        socketPath: String,
        explicitPassword: String?,
        params: [String: String]
    ) -> Task<Void, Never> {
        let report = SSHPTYTerminalReadinessReport(
            socketPath: socketPath,
            explicitPassword: explicitPassword,
            params: params,
            attemptTimeout: Self.sshPTYTerminalConnectedResponseTimeoutSeconds,
            retryDelay: Self.sshPTYTerminalConnectedRetryDelaySeconds,
            maximumRetryDelay: Self.sshPTYTerminalConnectedMaximumRetryDelaySeconds
        )
        return Task.detached(priority: .userInitiated) {
            await report.deliverUntilAcknowledged()
        }
    }

    private func sshPTYBridgeReadErrorIsEOF(_ errnoValue: Int32) -> Bool {
        switch errnoValue {
        case ECONNRESET, ECONNABORTED, ENOTCONN:
            return true
        default:
            return false
        }
    }

    private func cliStrictInt(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber {
            let double = number.doubleValue
            guard double.rounded(.towardZero) == double else { return nil }
            return number.intValue
        }
        return nil
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            var remaining = rawBuffer.count
            var cursor = base
            while remaining > 0 {
                let written = Darwin.write(fd, cursor, remaining)
                if written > 0 {
                    remaining -= written
                    cursor = cursor.advanced(by: written)
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    throw CLIError(
                        message: "ssh-pty-attach: bridge write failed",
                        exitCode: SSHPTYAttachExitCode.retryableTransient
                    )
                }
            }
        }
    }

    private func runSSHSessionEnd(commandArgs: [String], client: SocketClient) throws {
        let lifecycleOnly = commandArgs.contains("--lifecycle-only")
        let relayPort: Int?
        if let relayPortRaw = optionValue(commandArgs, name: "--relay-port") {
            guard let parsedRelayPort = Int(relayPortRaw), parsedRelayPort > 0 else {
                throw CLIError(message: "ssh-session-end requires --relay-port <port>")
            }
            relayPort = parsedRelayPort
        } else {
            guard lifecycleOnly else {
                throw CLIError(message: "ssh-session-end requires --relay-port <port>")
            }
            relayPort = nil
        }
        let workspaceRaw = optionValue(commandArgs, name: "--workspace") ?? ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"]
        let surfaceRaw = optionValue(commandArgs, name: "--surface") ?? ProcessInfo.processInfo.environment["CMUX_SURFACE_ID"]
        guard let workspaceRaw,
              let workspaceId = try normalizeWorkspaceHandle(workspaceRaw, client: client),
              !workspaceId.isEmpty else {
            throw CLIError(message: "ssh-session-end requires --workspace or CMUX_WORKSPACE_ID")
        }
        guard let surfaceRaw,
              let surfaceId = try normalizeSurfaceHandle(surfaceRaw, client: client, workspaceHandle: workspaceId),
              !surfaceId.isEmpty else {
            throw CLIError(message: "ssh-session-end requires --surface or CMUX_SURFACE_ID")
        }
        let sessionID = Self.normalizedEnvValue(optionValue(commandArgs, name: "--session-id"))
        let lifecycleID = Self.normalizedEnvValue(optionValue(commandArgs, name: "--lifecycle-id"))
        let terminalLifecycleID = Self.normalizedEnvValue(
            optionValue(commandArgs, name: "--terminal-lifecycle-id") ??
                ProcessInfo.processInfo.environment["CMUX_TERMINAL_LIFECYCLE_ID"]
        )
        if !lifecycleOnly, terminalLifecycleID == nil {
            throw CLIError(
                message:
                    "ssh-session-end requires --terminal-lifecycle-id or CMUX_TERMINAL_LIFECYCLE_ID"
            )
        }
        var params: [String: Any] = [
            "workspace_id": workspaceId,
            "surface_id": surfaceId,
            "lifecycle_only": lifecycleOnly,
        ]
        if let relayPort { params["relay_port"] = relayPort }
        if let terminalLifecycleID {
            params["terminal_lifecycle_id"] = terminalLifecycleID
        }
        if let sessionID, let lifecycleID {
            params["session_id"] = sessionID
            params["lifecycle_id"] = lifecycleID
        }
        _ = try client.sendV2(method: "workspace.remote.terminal_session_end", params: params)
        if let sessionID, let lifecycleID {
            SSHPTYAttachReplayState(sessionID: sessionID, lifecycleID: lifecycleID).remove()
        }
    }

    private func runRemoteDaemonStatus(commandArgs: [String], jsonOutput: Bool) throws {
        let requestedOS = optionValue(commandArgs, name: "--os")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedArch = optionValue(commandArgs, name: "--arch")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = resolvedVersionInfo()
        let manifest = remoteDaemonManifest()
        let platform = defaultRemoteDaemonPlatform(requestedOS: requestedOS, requestedArch: requestedArch)
        let cacheURL = remoteDaemonCacheURL(version: manifest?.appVersion ?? remoteDaemonVersionString(from: info), goOS: platform.goOS, goArch: platform.goArch)
        let cacheExists = FileManager.default.fileExists(atPath: cacheURL.path)
        let cacheSHA = cacheExists ? try? sha256Hex(forFile: cacheURL) : nil
        let entry = manifest?.entry(goOS: platform.goOS, goArch: platform.goArch)
        let cacheVerified = (entry != nil && cacheSHA?.lowercased() == entry?.sha256.lowercased())
        let releaseTag = manifest?.releaseTag ?? "unknown"
        let assetName = entry?.assetName ?? "unknown"
        let downloadURL = entry?.downloadURL ?? "unknown"
        let checksumsAssetName = manifest?.checksumsAssetName ?? "unknown"
        let checksumsURL = manifest?.checksumsURL ?? "unknown"
        let downloadCommand = "gh release download \(releaseTag) --repo manaflow-ai/cmux --pattern \(assetName)"
        let downloadChecksumsCommand = "gh release download \(releaseTag) --repo manaflow-ai/cmux --pattern \(checksumsAssetName)"
        let checksumVerifyCommand = "shasum -a 256 -c \(checksumsAssetName) --ignore-missing"
        let signerWorkflow = releaseTag == "nightly" || releaseTag == "rc"
            ? "manaflow-ai/cmux/.github/workflows/nightly.yml"
            : "manaflow-ai/cmux/.github/workflows/release.yml"
        let verifyCommand = "gh attestation verify ./\(assetName) --repo manaflow-ai/cmux --signer-workflow \(signerWorkflow)"

        let payload: [String: Any] = [
            "app_version": remoteDaemonVersionString(from: info),
            "build": info["CFBundleVersion"] ?? NSNull(),
            "commit": info["CMUXCommit"] ?? NSNull(),
            "manifest_present": manifest != nil,
            "release_tag": releaseTag,
            "release_url": manifest?.releaseURL ?? NSNull(),
            "target_goos": platform.goOS,
            "target_goarch": platform.goArch,
            "asset_name": assetName,
            "download_url": downloadURL,
            "checksums_asset_name": checksumsAssetName,
            "checksums_url": checksumsURL,
            "expected_sha256": entry?.sha256 ?? NSNull(),
            "cache_path": cacheURL.path,
            "cache_exists": cacheExists,
            "cache_sha256": cacheSHA ?? NSNull(),
            "cache_verified": cacheVerified,
            "dev_local_build_fallback": ProcessInfo.processInfo.environment["CMUX_REMOTE_DAEMON_ALLOW_LOCAL_BUILD"] == "1",
            "download_command": downloadCommand,
            "download_checksums_command": downloadChecksumsCommand,
            "checksum_verify_command": checksumVerifyCommand,
            "attestation_verify_command": verifyCommand,
        ]

        if jsonOutput {
            print(jsonString(payload))
            return
        }

        print("app version: \(payload["app_version"] as? String ?? "unknown")")
        if let build = payload["build"] as? String {
            print("build: \(build)")
        }
        if let commit = payload["commit"] as? String {
            print("commit: \(commit)")
        }
        print("manifest: \(manifest != nil ? "present" : "missing")")
        print("platform: \(platform.goOS)/\(platform.goArch)")
        print("release: \(releaseTag)")
        print("asset: \(assetName)")
        print("download url: \(downloadURL)")
        print("checksums asset: \(checksumsAssetName)")
        print("checksums: \(checksumsURL)")
        if let expectedSHA = entry?.sha256 {
            print("expected sha256: \(expectedSHA)")
        }
        print("cache: \(cacheURL.path)")
        print("cache exists: \(cacheExists ? "yes" : "no")")
        if let cacheSHA {
            print("cache sha256: \(cacheSHA)")
        }
        print("cache verified: \(cacheVerified ? "yes" : "no")")
        print("download command: \(downloadCommand)")
        print("download checksums: \(downloadChecksumsCommand)")
        print("verify checksum: \(checksumVerifyCommand)")
        print("attestation verify: \(verifyCommand)")
        if manifest == nil {
            print("note: this build has no embedded remote daemon manifest. Set CMUX_REMOTE_DAEMON_ALLOW_LOCAL_BUILD=1 only for dev builds.")
        }
    }

    private func defaultRemoteDaemonPlatform(requestedOS: String?, requestedArch: String?) -> (goOS: String, goArch: String) {
        let normalizedOS = requestedOS?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedArch = requestedArch?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let goOS = (normalizedOS?.isEmpty == false ? normalizedOS! : hostGoOS())
        let goArch = (normalizedArch?.isEmpty == false ? normalizedArch! : hostGoArch())
        return (goOS, goArch)
    }

    private func hostGoOS() -> String {
#if os(macOS)
        return "darwin"
#elseif os(Linux)
        return "linux"
#else
        return "unknown"
#endif
    }

    private func hostGoArch() -> String {
#if arch(arm64)
        return "arm64"
#elseif arch(x86_64)
        return "amd64"
#else
        return "unknown"
#endif
    }

    private func remoteDaemonManifest() -> RemoteDaemonManifest? {
        for plistURL in candidateInfoPlistURLs() {
            guard let raw = NSDictionary(contentsOf: plistURL) as? [String: Any],
                  let rawManifest = raw["CMUXRemoteDaemonManifestJSON"] as? String,
                  let data = rawManifest.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let manifest = try? JSONDecoder().decode(RemoteDaemonManifest.self, from: data) else {
                continue
            }
            return manifest
        }
        return nil
    }

    private func remoteDaemonVersionString(from info: [String: String]) -> String {
        info["CFBundleShortVersionString"] ?? "dev"
    }

    private func remoteDaemonCacheURL(version: String, goOS: String, goArch: String) -> URL {
        // Cache under the non-TCC cmux state directory rather than Application
        // Support: the separately-signed CLI downloads these on `cmux ssh`, and a
        // cross-identity reach into the app's Application Support data triggers the
        // macOS Sequoia "access data from other apps" prompt
        // (https://github.com/manaflow-ai/cmux/issues/5146). The app's
        // RemoteDaemonManifestRepository.cachedBinaryURL resolves the same path. The CLI is
        // a composition root, so it names the concrete `FileManager.default` here.
        return CmuxStateDirectory.url(homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("remote-daemons", isDirectory: true)
            .appendingPathComponent(version, isDirectory: true)
            .appendingPathComponent("\(goOS)-\(goArch)", isDirectory: true)
            .appendingPathComponent("cmuxd-remote", isDirectory: false)
    }

    private func sha256Hex(forFile url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func hasSSHOptionKey(_ options: [String], key: String) -> Bool {
        SSHAgentSocketResolver().hasOptionKey(options, key: key)
    }

    private func deferredRemoteReconnectLocalCommandScript(
        in options: [String],
        localCLIPath: String?,
        foregroundAuthToken: String
    ) -> String? {
        guard shouldDeferRemoteReconnect(in: options) else { return nil }
        let preferredCLIPath = localCLIPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let launch = SSHForegroundAuthenticationLaunch(token: foregroundAuthToken)
        var lines: [String] = [
            preferredCLIPath.map { "cmux_reconnect_cli=\(shellQuote($0));" } ?? "cmux_reconnect_cli=\"\";",
            "cmux_reconnect_socket=\"${CMUX_SOCKET_PATH:-${CMUX_SOCKET:-}}\";",
            "if [ -z \"$cmux_reconnect_cli\" ] && [ -n \"${CMUX_BUNDLED_CLI_PATH:-}\" ]; then cmux_reconnect_cli=\"$CMUX_BUNDLED_CLI_PATH\"; fi;",
            "if [ ! -x \"$cmux_reconnect_cli\" ]; then cmux_reconnect_cli=\"$(command -v cmux 2>/dev/null || true)\"; fi;",
            "if [ -n \"${CMUX_WORKSPACE_ID:-}\" ]; then",
            "if [ -z \"$cmux_reconnect_socket\" ]; then printf '%s\\n' 'cmux: deferred SSH reconnect skipped, local cmux socket not found' >&2;",
            "elif [ -z \"$cmux_reconnect_cli\" ] || [ ! -x \"$cmux_reconnect_cli\" ]; then printf '%s\\n' 'cmux: deferred SSH reconnect skipped, local cmux CLI not found' >&2;",
            "else",
        ]
        lines += launch.tokenLoadShellLines(into: "cmux_reconnect_token")
        lines += SSHForegroundAuthenticationLaunch.readyShellLines(
            tokenVariable: "cmux_reconnect_token",
            payloadVariable: "cmux_reconnect_payload",
            cliVariable: "cmux_reconnect_cli",
            socketVariable: "cmux_reconnect_socket",
            requireSuccess: false
        )
        lines += [
            "fi;",
            "fi;",
            "unset cmux_reconnect_socket cmux_reconnect_cli;",
        ]
        return lines.joined(separator: " ")
    }

    private func shouldDeferRemoteReconnect(in options: [String]) -> Bool {
        sshOptionsSupportReusableForegroundAuth(options)
    }

    internal func sshOptionsSupportReusableForegroundAuth(_ options: [String]) -> Bool {
        guard !hasSSHOptionKey(options, key: "LocalCommand"),
              !hasSSHOptionKey(options, key: "PermitLocalCommand") else {
            return false
        }

        guard let controlPath = sshOptionValue(named: "ControlPath", in: options)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !controlPath.isEmpty,
              controlPath.lowercased() != "none" else {
            return false
        }

        let controlMaster = sshOptionValue(named: "ControlMaster", in: options)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if sshOptionValueIsDisabled(controlMaster) {
            return false
        }

        let controlPersist = sshOptionValue(named: "ControlPersist", in: options)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !sshOptionValueIsDisabled(controlPersist, zeroIsDisabled: false)
    }

    private func sshOptionValueIsDisabled(_ rawValue: String?, zeroIsDisabled: Bool = true) -> Bool {
        let normalized = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let normalized else { return false }
        return ["no", "false", "off"].contains(normalized) || (zeroIsDisabled && normalized == "0")
    }

    private func normalizedSSHIdentityPath(_ rawPath: String?) -> String? {
        guard let rawPath else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if !expanded.isEmpty {
                return expanded
            }
        }
        return trimmed
    }

    func shellQuote(_ value: String) -> String {
        value.posixShellWord
    }

    func execInteractiveProgram(
        launchPath: String,
        arguments: [String]
    ) throws -> Never {
        var argv = ([launchPath] + arguments).map { strdup($0) }
        defer {
            for item in argv {
                free(item)
            }
        }
        argv.append(nil)

        let code = cliExecFailureErrno {
            if launchPath.contains("/") {
                execv(launchPath, &argv)
            } else {
                execvp(launchPath, &argv)
            }
        }
        throw CLIError(message: "Failed to launch \(launchPath): \(String(cString: strerror(code)))")
    }

    private func sshOptionValue(named key: String, in options: [String]) -> String? {
        SSHAgentSocketResolver().optionValue(named: key, in: options)
    }

    func cliDebugLog(_ message: @autoclosure () -> String) {
#if DEBUG
        let trimmedExplicit = ProcessInfo.processInfo.environment["CMUX_DEBUG_LOG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String? = {
            if let trimmedExplicit, !trimmedExplicit.isEmpty {
                return trimmedExplicit
            }
            return OwnedMarkerFileReader().trimmedContents(atPath: "/tmp/cmux-last-debug-log-path")
        }()
        guard let path else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(timestamp) [cmux-cli] \(message())\n"
        guard let data = line.data(using: .utf8),
              let handle = OwnedFileAppendOpener().fileHandle(atPath: path) else { return }
        defer { try? handle.close() }
        try? handle.write(contentsOf: data)
#endif
    }

    private func runProcess(
        executablePath: String,
        arguments: [String],
        stdinText: String? = nil,
        timeout: TimeInterval? = nil
    ) -> (status: Int32, stdout: String, stderr: String) {
        let result = CLIProcessRunner.runProcess(
            executablePath: executablePath,
            arguments: arguments,
            stdinText: stdinText,
            timeout: timeout
        )
        return (result.status, result.stdout, result.stderr)
    }

    /// Parses options-free browser arguments through the shared, privacy-safe parser.
    private func parseWindows(_ response: String) -> [WindowInfo] {
        guard response != "No windows" else { return [] }
        return response
            .split(separator: "\n")
            .compactMap { line in
                let raw = String(line)
                let key = raw.hasPrefix("*")
                let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: "* "))
                let parts = cleaned.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                guard parts.count >= 2 else { return nil }
                let indexText = parts[0].replacingOccurrences(of: ":", with: "")
                guard let index = Int(indexText) else { return nil }
                let id = parts[1]

                var selectedWorkspaceId: String?
                var workspaceCount: Int = 0
                for token in parts.dropFirst(2) {
                    if token.hasPrefix("selected_workspace=") {
                        let v = token.replacingOccurrences(of: "selected_workspace=", with: "")
                        selectedWorkspaceId = (v == "none") ? nil : v
                    } else if token.hasPrefix("workspaces=") {
                        let v = token.replacingOccurrences(of: "workspaces=", with: "")
                        workspaceCount = Int(v) ?? 0
                    }
                }

                return WindowInfo(
                    index: index,
                    id: id,
                    key: key,
                    selectedWorkspaceId: selectedWorkspaceId,
                    workspaceCount: workspaceCount
                )
            }
    }

    private func parseNotifications(_ response: String) -> [NotificationInfo] {
        guard response != "No notifications" else { return [] }
        return response
            .split(separator: "\n")
            .compactMap { line in
                let raw = String(line)
                let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                let payload = parts[1].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard payload.count >= 7 else { return nil }
                let notifId = payload[0]
                let workspaceId = payload[1]
                let surfaceRaw = payload[2]
                let surfaceId = surfaceRaw == "none" ? nil : surfaceRaw
                let readText = payload[3]
                let title = payload[4]
                let subtitle = payload[5]
                let body: String
                let createdAt: String?
                let tabTitle: String?
                let trailingTabTitle = payload.count >= 9 ? decodeNotificationListTrailingField(payload[payload.count - 1]) : nil
                if payload.count >= 9,
                   isNotificationListCreatedAtField(payload[payload.count - 2]),
                   let trailingTabTitle {
                    body = payload[6..<(payload.count - 2)].joined(separator: "|")
                    createdAt = payload[payload.count - 2].isEmpty ? nil : payload[payload.count - 2]
                    tabTitle = trailingTabTitle.isEmpty ? nil : trailingTabTitle
                } else {
                    body = payload[6...].joined(separator: "|")
                    createdAt = nil
                    tabTitle = nil
                }
                return NotificationInfo(
                    id: notifId,
                    workspaceId: workspaceId,
                    surfaceId: surfaceId,
                    isRead: readText == "read",
                    title: title,
                    subtitle: subtitle,
                    body: body,
                    createdAt: createdAt,
                    tabTitle: tabTitle
                )
            }
    }

    private func isNotificationListCreatedAtField(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value) != nil
    }

    private func decodeNotificationListTrailingField(_ value: String) -> String? {
        guard value.hasPrefix("pct:") else { return nil }
        return String(value.dropFirst(4))
            .replacingOccurrences(of: "%0D", with: "\r")
            .replacingOccurrences(of: "%0A", with: "\n")
            .replacingOccurrences(of: "%7C", with: "|")
            .replacingOccurrences(of: "%25", with: "%")
    }

    /// The caller's own workspace, from the `CMUX_WORKSPACE_ID` the app injects into every
    /// terminal surface. Nil when unset/blank/non-UUID, or when an explicit window is
    /// targeted (the caller's workspace may live in another window). Resolvers prefer this
    /// over the focused workspace so a command defaults to where it was invoked from.
    private func callerWorkspaceIdFromEnvironment(windowHandle: String?) -> String? {
        guard windowHandle == nil else { return nil }
        let value = (ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return isUUID(value) ? value : nil
    }

    func resolveWorkspaceId(
        _ raw: String?,
        client: SocketClient,
        windowHandle: String? = nil,
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil
    ) throws -> String {
        if let raw, isUUID(raw) {
            return raw
        }
        if let raw, isHandleRef(raw) {
            if let windowHandle {
                let listed = try client.sendV2(method: "workspace.list", params: ["window_id": windowHandle], responseTimeout: responseTimeout, deadline: deadline)
                let items = listed["workspaces"] as? [[String: Any]] ?? []
                for item in items where (item["ref"] as? String) == raw {
                    if let id = item["id"] as? String { return id }
                }
            } else {
                // Resolve ref to UUID — search across all windows.
                //
                // Try the parameterless read first. It is served from the
                // published snapshot rather than a live main-actor hop, and it is
                // on the relay allowlist, so the common case costs one cheap RPC
                // on both the local and the relay path.
                if let listed = try? client.sendV2(method: "workspace.list", responseTimeout: responseTimeout, deadline: deadline) {
                    let items = listed["workspaces"] as? [[String: Any]] ?? []
                    for item in items where (item["ref"] as? String) == raw {
                        if let id = item["id"] as? String { return id }
                    }
                }
                // Over a relay the cross-window scan cannot run at all: both
                // `window.list` and `workspace.list` carrying a `window_id` are off
                // the allowlist (`RemoteRelayRoutingSchema`). Hand the ref to the
                // host, which resolves it against its own handle registry, rather
                // than spending a doomed round trip to learn that.
                if client.isRelayBacked { return raw }
                var scannedEveryWindow = false
                if let windows = try? client.sendV2(method: "window.list", responseTimeout: responseTimeout, deadline: deadline) {
                    let windowList = windows["windows"] as? [[String: Any]] ?? []
                    scannedEveryWindow = !windowList.isEmpty
                    for window in windowList {
                        guard let windowId = window["id"] as? String else {
                            scannedEveryWindow = false
                            continue
                        }
                        guard let listed = try? client.sendV2(method: "workspace.list", params: ["window_id": windowId], responseTimeout: responseTimeout, deadline: deadline) else {
                            // A window that closed between the two calls, or an
                            // admission backoff, leaves a hole in the scan.
                            scannedEveryWindow = false
                            continue
                        }
                        guard let items = listed["workspaces"] as? [[String: Any]] else {
                            // An unreadable payload is a hole in the scan, not an empty window.
                            scannedEveryWindow = false
                            continue
                        }
                        for item in items where (item["ref"] as? String) == raw {
                            if let id = item["id"] as? String { return id }
                        }
                    }
                }
                // Only claim the ref is absent after actually reading every window.
                // A partial scan that reported "not found" would be the same
                // confidently-wrong error this change exists to remove.
                guard scannedEveryWindow else { return raw }
            }
            let notFound = String(localized: "cli.rightSidebar.error.workspaceRefNotFound", defaultValue: "Workspace ref not found")
            throw CLIError(message: "\(notFound): \(raw)")
        }

        if let raw, let index = Int(raw) {
            var params: [String: Any] = [:]
            if let windowHandle { params["window_id"] = windowHandle }
            let listed = try client.sendV2(method: "workspace.list", params: params, responseTimeout: responseTimeout, deadline: deadline)
            let items = listed["workspaces"] as? [[String: Any]] ?? []
            for item in items where intFromAny(item["index"]) == index {
                if let id = item["id"] as? String { return id }
            }
            throw CLIError(message: "Workspace index not found")
        }

        // Reached only when `raw` was nil, blank, or nonblank-but-unrecognized (valid
        // UUID/ref/index selectors returned or threw above). An explicit, nonblank,
        // unrecognized selector (e.g. a typo) fails closed regardless of caller/window, so a
        // malformed name never silently resolves to — and mutates — a different workspace.
        if let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError(message: "Workspace not found: \(raw)")
        }

        // `raw` is nil (omitted) or blank. Prefer the caller's own workspace over the
        // focused one, so a background agent that omits/empties --workspace never silently
        // acts on whatever workspace is selected in the foreground.
        if let callerWorkspaceId = callerWorkspaceIdFromEnvironment(windowHandle: windowHandle) {
            return callerWorkspaceId
        }

        // No caller workspace. An explicit but blank selector (the dangerous
        // `--workspace "${CMUX_WORKSPACE_ID:-}"`-expands-to-empty case) fails closed; only a
        // truly omitted selector, or an explicit --window, uses the window's selection.
        if windowHandle == nil, raw != nil {
            throw CLIError(message: "No workspace selected: --workspace was blank and CMUX_WORKSPACE_ID is unset")
        }

        var currentParams: [String: Any] = [:]
        if let windowHandle {
            currentParams["window_id"] = windowHandle
        }
        let current = try client.sendV2(method: "workspace.current", params: currentParams, responseTimeout: responseTimeout, deadline: deadline)
        if let wsId = current["workspace_id"] as? String { return wsId }
        throw CLIError(message: "No workspace selected")
    }

    private func resolveSurfaceId(
        _ raw: String?,
        workspaceId: String,
        client: SocketClient,
        responseTimeout: TimeInterval? = nil,
        deadline: Date? = nil
    ) throws -> String {
        let listed = try client.sendV2(
            method: "surface.list",
            params: ["workspace_id": workspaceId],
            responseTimeout: responseTimeout,
            deadline: deadline
        )
        let items = listed["surfaces"] as? [[String: Any]] ?? []

        if let raw {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw CLIError(message: String(
                    localized: "cli.surface.error.handleBlank",
                    defaultValue: "Surface handle is blank"
                ))
            }
            if isUUID(trimmed) {
                for item in items where surfaceHandleMatches(trimmed, item: item) {
                    if let id = item["id"] as? String { return id }
                }
                throw CLIError(message: localizedFormat(
                    "cli.surface.error.notFound",
                    defaultValue: "Surface not found: %@",
                    trimmed
                ))
            }
            if isHandleRef(trimmed) {
                for item in items where surfaceHandleMatches(trimmed, item: item) {
                    if let id = item["id"] as? String { return id }
                }
                throw CLIError(message: localizedFormat(
                    "cli.surface.error.refNotFound",
                    defaultValue: "Surface ref not found: %@",
                    trimmed
                ))
            }
            guard let index = Int(trimmed) else {
                throw CLIError(message: localizedFormat(
                    "cli.surface.error.invalidHandle",
                    defaultValue: "Invalid surface handle: %@ (expected UUID, ref like surface:1, or index)",
                    trimmed
                ))
            }
            for item in items where intFromAny(item["index"]) == index {
                if let id = item["id"] as? String { return id }
            }
            throw CLIError(message: String(
                localized: "cli.surface.error.indexNotFound",
                defaultValue: "Surface index not found"
            ))
        }

        if let focused = items.first(where: { ($0["focused"] as? Bool) == true }) {
            if let id = focused["id"] as? String { return id }
        }

        throw CLIError(message: "Couldn't resolve a surface ID. Pass --surface or run 'cmux list-pane-surfaces' to list surfaces.")
    }

    /// Resolves the target shared by `notify` creation and `notify --clear`.
    ///
    /// Explicit non-UUID handles are resolved to a concrete workspace/surface
    /// pair for targeted delivery. UUID surfaces retain the create command's
    /// existing pass-through behavior, while clear mode asks for the concrete
    /// pair so it cannot accidentally clear a different scope.
    private func resolveNotifyTarget(
        explicitWorkspaceArg: String?,
        explicitSurfaceArg: String?,
        windowRaw: String?,
        windowHandle: String?,
        preferTTYFallback: Bool,
        environment: [String: String],
        client: SocketClient,
        resolveExplicitSurface: Bool
    ) throws -> NotifyTargetResolution {
        let hasExplicitHandle = [explicitWorkspaceArg, explicitSurfaceArg]
            .compactMap { $0 }
            .contains { !isUUID($0) }

        if let explicitSurfaceArg {
            let explicitWorkspaceID = try explicitWorkspaceArg.map {
                try resolveWorkspaceId($0, client: client, windowHandle: windowHandle)
            }
            if resolveExplicitSurface || hasExplicitHandle {
                let target: (workspaceId: String, surfaceId: String)
                if let windowHandle, explicitWorkspaceArg == nil {
                    target = try resolveSurfaceTargetInWindow(
                        explicitSurfaceArg,
                        windowHandle: windowHandle,
                        client: client
                    )
                } else {
                    if resolveExplicitSurface, explicitWorkspaceArg == nil, windowHandle == nil {
                        throw CLIError(message: String(
                            localized: "cli.error.notifyClearSurfaceRequiresTarget",
                            defaultValue: "notify --clear --surface requires workspace or window context; specify --workspace or --window"
                        ))
                    }
                    let workspaceRaw = explicitWorkspaceArg
                        ?? (windowRaw == nil ? environment["CMUX_WORKSPACE_ID"] : nil)
                    let workspaceID = if let explicitWorkspaceID {
                        explicitWorkspaceID
                    } else {
                        try resolveWorkspaceId(workspaceRaw, client: client)
                    }
                    let surfaceID = try resolveSurfaceId(
                        explicitSurfaceArg,
                        workspaceId: workspaceID,
                        client: client
                    )
                    target = (workspaceID, surfaceID)
                }
                return .surface(
                    rawSurface: explicitSurfaceArg,
                    workspaceID: target.workspaceId,
                    resolvedSurfaceID: target.surfaceId,
                    useTargetedDelivery: hasExplicitHandle
                )
            }
            return .surface(
                rawSurface: explicitSurfaceArg,
                workspaceID: explicitWorkspaceID,
                resolvedSurfaceID: nil,
                useTargetedDelivery: false
            )
        }

        if let windowHandle {
            let workspaceID = try explicitWorkspaceArg.map {
                try resolveWorkspaceId($0, client: client, windowHandle: windowHandle)
            } ?? requireCurrentWorkspaceId(
                windowHandle: windowHandle,
                client: client,
                command: "notify"
            )
            return .workspace(workspaceID)
        }

        var callerParams: [String: Any] = [
            "caller": true,
            "prefer_tty": preferTTYFallback && explicitWorkspaceArg == nil,
        ]
        let workspaceArg = explicitWorkspaceArg ?? environment["CMUX_WORKSPACE_ID"]
        if let workspaceArg, isUUID(workspaceArg) || explicitWorkspaceArg != nil {
            callerParams["preferred_workspace_id"] = isUUID(workspaceArg)
                ? workspaceArg
                : try resolveWorkspaceId(workspaceArg, client: client)
        }
        if let surfaceID = environment["CMUX_SURFACE_ID"], isUUID(surfaceID) {
            callerParams["preferred_surface_id"] = surfaceID
        }
        if let callerTTY = resolveCallerTTYName() {
            callerParams["caller_tty"] = callerTTY
        }
        return .caller(callerParams)
    }

    private func resolveSurfaceTargetInWindow(
        _ raw: String,
        windowHandle: String,
        client: SocketClient
    ) throws -> (workspaceId: String, surfaceId: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError(message: "Invalid surface handle")
        }
        let wantedIndex = Int(trimmed)
        if wantedIndex == nil, !isUUID(trimmed), !isHandleRef(trimmed) {
            throw CLIError(message: "Invalid surface handle: \(trimmed) (expected UUID, ref like surface:1, or index)")
        }

        if wantedIndex != nil {
            let workspaceId = try requireCurrentWorkspaceId(
                windowHandle: windowHandle,
                client: client,
                command: "notify"
            )
            let surfacePayload = try client.sendV2(
                method: "surface.list",
                params: [
                    "workspace_id": workspaceId,
                    "window_id": windowHandle,
                ]
            )
            let surfaces = surfacePayload["surfaces"] as? [[String: Any]] ?? []
            for surface in surfaces where intFromAny(surface["index"]) == wantedIndex {
                if let surfaceId = surface["id"] as? String, !surfaceId.isEmpty {
                    return (workspaceId, surfaceId)
                }
            }
            throw CLIError(message: "Surface index not found in current workspace")
        }

        let workspacePayload = try client.sendV2(method: "workspace.list", params: ["window_id": windowHandle])
        let workspaces = workspacePayload["workspaces"] as? [[String: Any]] ?? []
        for workspace in workspaces {
            guard let workspaceId = workspace["id"] as? String, !workspaceId.isEmpty else {
                continue
            }
            let surfacePayload = try client.sendV2(
                method: "surface.list",
                params: [
                    "workspace_id": workspaceId,
                    "window_id": windowHandle,
                ]
            )
            let surfaces = surfacePayload["surfaces"] as? [[String: Any]] ?? []
            for surface in surfaces {
                let matchesIndex = wantedIndex.map { intFromAny(surface["index"]) == $0 } ?? false
                let matchesHandle = wantedIndex == nil && surfaceHandleMatches(trimmed, item: surface)
                guard matchesIndex || matchesHandle else { continue }
                if let surfaceId = surface["id"] as? String, !surfaceId.isEmpty {
                    return (workspaceId, surfaceId)
                }
            }
        }

        throw CLIError(message: "Surface not found in window")
    }

    /// Return the help/usage text for a subcommand, or nil if the command is unknown.
    private func subcommandUsage(_ command: String) -> String? {
        let initialCommandDescription = String(
            localized: "cli.terminalCreation.help.initialCommandDescription",
            defaultValue: "Run this as the new terminal's initial command"
        )
        switch command {
        case "agent":
            return """
            Local agents:
              cmux agent hibernate <surface>   Hibernate one idle, off-screen agent now
              cmux agent wake <surface>        Resume a hibernated agent in place
            See `cmux agent-hibernation --help`.
            """
        case "todo":
            return "cmux todo is disabled in cmuxlite."
        case "comments":
            return Self.commentsUsage
        case "review":
            return Self.reviewUsage
        case "vault":
            return "Usage: cmux vault (disabled in cmuxlite)"
        case "recover":
            return "Usage: cmux recover (disabled in cmuxlite)"
        case "ping":
            return """
            Usage: cmux ping

            Check connectivity to the cmux socket server.
            """
        case "iroh-diag":
            return String(
                localized: "cli.help.irohDiag",
                defaultValue: """
                Usage: cmux iroh-diag

                Print the host's Iroh Connection Report as a plain-language timeline,
                the same data as Settings > Networking > Connection Report.
                """
            )
        case "capabilities":
            return """
            Usage: cmux capabilities

            Print server capabilities as JSON.
            """
        case "canvas":
            return """
            Usage: cmux canvas <subcommand> [args] [--workspace <id|ref>]

            Control a workspace's freeform canvas layout.

            Subcommands:
              info                          Print layout mode and pane frames (z-order)
              mode <canvas|splits|toggle>   Switch layout mode
              set-frame <surface> --x <n> --y <n> --width <n> --height <n>
                                            Place one pane at an explicit frame
              align <command>               tidy, align-left, align-right, align-top,
                                            align-bottom, equalize-widths, equalize-heights,
                                            distribute-horizontally, distribute-vertically
              reveal [<surface>]            Scroll a pane into view (default: focused)
              overview                      Toggle fit-all overview zoom
              zoom <in|out|reset>           Step viewport magnification
              set-viewport --x <n> --y <n> [--zoom <n>]
                                            Center the viewport on a canvas point
                                            (optionally set magnification)
              new-pane [--type terminal|browser|simulator|chief]
                                            Create a new free-floating canvas pane
              join <surface> <target>       Move a surface into the pane hosting target (tab)
              break <surface>               Tear a surface out of its multi-tab pane
              select-tab <surface>          Select a surface as its pane's visible tab

            Example:
              cmux canvas mode canvas
              cmux canvas set-frame surface:1 --x 0 --y 0 --width 800 --height 520
              cmux canvas set-viewport --x 400 --y 260 --zoom 1.0
              cmux canvas new-pane --type terminal
              cmux canvas align tidy
            """
        case "events":
            let timeoutDescription = String(
                localized: "cli.events.help.timeout",
                defaultValue: "Exit unsuccessfully if no matching event arrives before the deadline"
            )
            let snapshotDescription = String(
                localized: "cli.events.help.snapshot",
                defaultValue: "Print the subscription snapshot and exit"
            )
            return """
            Usage: cmux events [options]

            Stream cmux events as newline-delimited JSON.

            Options:
              --after <seq>          Replay retained events after this sequence
              --cursor-file <path>   Read the starting sequence from a file and update it after each event
              --name <event>         Filter by event name, repeatable
              --category <name>      Filter by category, repeatable
              --reconnect            Reconnect forever and resume from the last received sequence
              --limit <n>            Exit after printing n event frames
              --timeout <seconds>    \(timeoutDescription)
              --snapshot             \(snapshotDescription)
              --no-ack               Do not print the subscription ack frame
              --no-heartbeat         Do not print heartbeat frames

            Examples:
              cmux events --category notification
              cmux events --cursor-file ~/.cache/cmux/events.seq --reconnect
              cmux events --after 42 --name feed.item.received
            """
        case "automation":
            return "Usage: cmux automation (disabled in cmuxlite)"
        case "rpc":
            return """
            Usage: cmux rpc <method> [json-params]

            Call a raw v2 method with an optional JSON object for params.
            Pass - to read the params from stdin, which keeps them out of the
            process arguments.
            Example: cmux rpc surface.report_tty '{"workspace_id":"...","surface_id":"...","tty_name":"ttys001"}'
            """
        case "help":
            return helpCommandUsage()
        case "docs":
            return docsUsage()
        case "settings":
            return settingsUsage()
        case "config":
            return configUsage()
        case "welcome":
            return """
            Usage: cmux welcome

            Show a welcome screen with the cmux logo and the default shortcuts.
            Auto-runs once on first launch.
            """
        case "shortcuts":
            return """
            Usage: cmux shortcuts

            Open the Settings window to Keyboard Shortcuts.
            """
        case "disable-browser":
            return """
            Usage: cmux disable-browser [--json]

            Disable cmux browser creation and link interception. This overrides
            browser settings from cmux.json until re-enabled.
            """
        case "enable-browser":
            return """
            Usage: cmux enable-browser [--json]

            Re-enable cmux browser creation and link interception.
            """
        case "browser-status":
            return """
            Usage: cmux browser-status [--json]

            Print whether cmux browser creation and link interception are enabled.
            """
        case "socket-status":
            return String(localized: "cli.socketControlStatus.help", defaultValue: "Usage: cmux socket-status [--json]")
        case "agent-hibernation":
            return "Usage: cmux agent-hibernation (disabled in cmuxlite)"
        case "restore-session":
            return String(localized: "cli.restoreSession.help", defaultValue: """
            Usage: cmux restore-session
                   cmux restore-session --from <stable|nightly|rc|staging|debug:<tag>|path>
                   cmux restore-session --export <path> [--force]

            Reopen the previous saved cmux session.

            If the app is already running, this restores the last saved session into the current app.
            If the app is not running, this launches cmux and lets startup restore reopen the saved session.

            Each cmux install (stable, nightly, rc, staging, tagged debug builds) saves its own session.
            --from <channel>  Reopen another install's saved session in this running cmux, for example
                              after trying nightly and switching back to stable. The session opens as
                              additional windows; the other install's saved file is only read.
            --from <path>     Reopen a session file written by --export.
            --export <path>   Write this cmux's saved session to a file. Pass --force to replace an
                              existing file.

            --from and --export require cmux to be running.
            """)
        case "restore":
            return String(localized: "cli.restore.help", defaultValue: """
            Usage: cmux restore [--surface <id|ref>] <kind> <checkpoint-id>
                   cmux restore <kind> <checkpoint-id> --surface <id|ref>
                   cmux restore --surface=<id|ref> <kind> <checkpoint-id>
                   cmux restore --surface [id|ref]

            Replace this CLI process with the persisted surface process. New
            records preserve launch arguments and cwd as structured values;
            command-only records from older builds use a compatibility shell.
            With no id or ref, --surface uses the calling cmux surface.
            """)
        case "fork", "sessions", "session-debug", "session":
            return "Removed in cmuxlite."
        case "feedback":
            return """
            Usage: cmux feedback
                   cmux feedback --email <email> --body <text> [--image <path> ...]

            Without args, open the Send Feedback modal in the running app.

            With args, submit feedback through the app using the same feedback pipeline as the modal.

            Flags:
              --email <email>   Contact email for follow-up
              --body <text>     Feedback body
              --image <path>    Attach an image file, repeat for multiple images

            Coding agents:
              Double check with the end user before sending anything. Review the message and attachments for secrets,
              private code, credentials, tokens, and other sensitive information first.
            """
        case "feed":
            return """
            Usage: cmux feed tui [--opentui|--legacy]
                   cmux feed clear [--yes|-y]

            Open the keyboard-first Feed TUI or manage persisted Feed workstream history.

            TUI options:
              --opentui        Force the OpenTUI implementation and fail if unavailable
              --legacy         Force the older built-in Swift TUI
            """
        case "hooks":
            return """
            Usage: cmux hooks setup [agent] [--agent <name>] [--yes|-y]
                   cmux hooks uninstall [agent] [--agent <name>] [--yes|-y]
                   cmux hooks setup kiro --global [--yes|-y]
                   cmux hooks uninstall kiro --global
                   cmux hooks <agent> install [--yes|-y]
                   cmux hooks <agent> uninstall [--yes|-y]
                   cmux hooks <agent> <event> [flags]
                   cmux hooks feed --source <agent> [--event <event>]

            Manage and run cmux agent hooks without adding one top-level command per
            agent. Antigravity, Claude Code, Grok, Muse, and Pi hooks are injected automatically by their cmux wrappers.

            Agents:
              codex, grok, opencode, pi, omp, campfire, amp, cursor, gemini, kiro, antigravity (alias: agy), rovodev (alias: rovo), hermes-agent, copilot, codebuddy, factory, qoder, muse

            Hook targets:
              setup              Install hooks for all supported agents on PATH
              uninstall          Remove hooks for all supported agents
              <agent> install    Install one agent integration
              <agent> uninstall  Remove one agent integration
              <agent> <event>    Internal hook entrypoint used by generated configs
              feed               Internal Feed decision bridge

            Generated files:
              ~/.config/opencode/plugins/cmux-session.js
              ~/.config/opencode/plugins/cmux-feed.js
              ~/.pi/agent/extensions/cmux-session.ts
              ~/.omp/agent/extensions/cmux-omp-session.ts
              ~/.campfire/agent/extensions/cmux-campfire-session.ts
              ~/.config/amp/plugins/cmux-session.ts
              ~/.kiro/agents/cmux.json
              ~/.kiro/hooks/cmux.json (kiro --global)
              See docs/agent-hooks.md for the full integration matrix.

            Examples:
              cmux hooks setup
              cmux hooks setup --agent codex
              cmux hooks setup rovo
              cmux hooks setup omp
              cmux hooks uninstall rovo
              cmux hooks codex install
              cmux hooks opencode install --project
              cmux hooks setup kiro --global
              cmux hooks uninstall
            """
        case "themes":
            return """
            Usage: cmux themes
                   cmux themes list
                   cmux themes set <theme>
                   cmux themes set --light <theme> [--dark <theme>]
                   cmux themes set --dark <theme> [--light <theme>]
                   cmux themes clear

            When run in a TTY, `cmux themes` opens an interactive theme picker with
            live app preview. Use `cmux themes list` for a plain listing.

            The picker previews the selected theme across the running cmux app and
            lets you apply it to the light theme, dark theme, or both defaults.

            Commands:
              list                      List available themes and mark the current light/dark defaults
              set <theme>               Set the same theme for both light and dark appearance
              set --light <theme>       Set the light appearance theme
              set --dark <theme>        Set the dark appearance theme
              clear                     Remove the cmux theme override and fall back to other config

            Examples:
              cmux themes
              cmux themes list
              cmux themes set "Catppuccin Mocha"
              cmux themes set --light "Catppuccin Latte" --dark "Catppuccin Mocha"
              cmux themes clear
            """
        case "import":
            return """
            Usage: cmux import [<terminal>] [--dry-run] [--yes] [--path <file>]

            Bring your look over from another terminal: font family and size, the 16
            ANSI colors plus foreground, background, cursor and selection colors,
            cursor style and blink, Option-as-Alt, padding, background opacity and
            blur, and scrollback.

            With no terminal, lists the terminals with settings on this Mac and, in a
            TTY, asks which one to import. Ghostty needs no import: cmux already reads
            ~/.config/ghostty/config.

            Colors go into a generated Ghostty theme in cmux's themes folder, which is
            then selected. Other settings go into cmux's own Ghostty config. Your
            ~/.config/ghostty/config and the other terminal's files are never changed.
            The command prints each line it will write, with the previous value, and
            lists anything it could not import, then asks before writing. Without a
            terminal to ask in (scripts, pipes) or with --json, it writes only when
            --yes is passed.

            Terminals:
              iterm2      iTerm2 default profile
              terminal    Terminal default profile
              alacritty   alacritty.toml (or legacy alacritty.yml) and its imports
              kitty       kitty.conf and its include files
              wezterm     wezterm.lua, literal assignments only (Lua logic is skipped)
              warp        a custom theme from ~/.warp/themes (colors only)

            Flags:
              --dry-run       Print the changes without writing anything
              --yes, -y       Write without asking; required to write from scripts or with --json
              --path <file>   Read this config file (or Warp theme) instead of the detected one
              --json          Print the plan as JSON (writes only with --yes)

            Examples:
              cmux import
              cmux import iterm2 --dry-run
              cmux import kitty
              cmux import warp --path ~/.warp/themes/solarized.yaml
            """
        case "claude-teams":
            return String(localized: "cli.claude-teams.usage", defaultValue: """
            Usage: cmux claude-teams [claude-args...]

            Launch Claude Code with agent teams enabled.

            This command:
              - defaults Claude teammate mode to auto
              - sets a tmux-like environment so Claude auto mode uses cmux splits
              - sets CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1
              - prepends a private tmux shim to PATH
              - forwards all remaining arguments to claude

            The tmux shim translates supported tmux window/pane commands into cmux
            workspace and split operations in the current cmux session.

            Examples:
              cmux claude-teams
              cmux claude-teams --continue
              cmux claude-teams --model sonnet
            """)
        case "codex-teams":
            return String(localized: "cli.codex-teams.usage", defaultValue: """
            Usage: cmux codex-teams [codex-args...]

            Launch Codex with cmux-managed subagent panes.

            This command:
              - starts a private Codex app-server on localhost
              - launches the root Codex TUI against that app-server
              - watches live Codex thread-spawn subagents
              - opens subagents up to depth 2 as native cmux splits
              - forwards all remaining arguments to codex

            Examples:
              cmux codex-teams
              cmux codex-teams --model gpt-5.4
              cmux codex-teams resume --last
            """)
        case "omo":
            return String(localized: "cli.omo.usage", defaultValue: """
            Usage: cmux omo [opencode-args...]

            Launch OpenCode with oh-my-openagent in a cmux-aware environment.

            oh-my-openagent orchestrates multiple AI models as specialized agents in
            parallel. This command sets up a tmux shim so agent panes become native
            cmux splits with sidebar metadata and notifications.

            This command:
              - sets a tmux-like environment so oh-my-openagent uses cmux splits
              - prepends a private tmux shim to PATH
              - forwards all remaining arguments to opencode

            The tmux shim translates tmux window/pane commands into cmux workspace
            and split operations in the current cmux session.

            Examples:
              cmux omo
              cmux omo --continue
              cmux omo --model claude-sonnet-4-6
            """)
        case "omx":
            return String(localized: "cli.omx.usage", defaultValue: """
            Usage: cmux omx [omx-args...]

            Launch Oh My Codex (OMX) with native cmux pane integration.

            OMX is a multi-agent orchestration layer for OpenAI Codex CLI. This
            command sets up a tmux shim so OMX team mode, HUD, and agent panes
            become native cmux splits.

            This command:
              - sets a tmux-like environment so OMX uses cmux splits
              - prepends a private tmux shim to PATH
              - forwards all remaining arguments to omx

            Install: npm install -g oh-my-codex

            Examples:
              cmux omx
              cmux omx --madmax --high
              cmux omx team
            """)
        case "omc":
            return String(localized: "cli.omc.usage", defaultValue: """
            Usage: cmux omc [omc-args...]

            Launch Oh My Claude Code (OMC) with native cmux pane integration.

            OMC is a multi-agent orchestration system for Claude Code with
            specialized agents, smart model routing, and team pipelines. This
            command sets up a tmux shim so OMC team mode and agent panes become
            native cmux splits.

            This command:
              - sets a tmux-like environment so OMC uses cmux splits
              - prepends a private tmux shim to PATH
              - injects NODE_OPTIONS restore module for Claude compatibility
              - forwards all remaining arguments to omc

            Install: npm install -g oh-my-claude-sisyphus

            Examples:
              cmux omc
              cmux omc team 3:claude "implement feature"
              cmux omc --watch
            """)
        case "identify":
            return """
            Usage: cmux identify [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--no-caller]

            Print server identity and caller context details.

            Flags:
              --workspace <id|ref|index>   Caller workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Caller surface context (default: $CMUX_SURFACE_ID)
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
              --no-caller                  Omit caller context from the request
            """
        case "list-windows":
            return """
            Usage: cmux list-windows

            List open windows.
            """
        case "current-window":
            return """
            Usage: cmux current-window

            Print the currently selected window ID.
            """
        case "new-window":
            return String(localized: "cli.help.newWindow", defaultValue: """
            Usage: cmux new-window [--name <title>]

            Create a new window.

            Flags:
              --name <title>   Set the initial workspace and window title before the window appears.

            Examples:
              cmux new-window
              cmux new-window --name "Build server"
            """)
        case "focus-window":
            return """
            Usage: cmux focus-window --window <id|ref|index>

            Focus (bring to front) the specified window.

            Flags:
              --window <id|ref|index>   Window to focus (required)

            Example:
              cmux focus-window --window 0
              cmux focus-window --window window:1
            """
        case "close-window":
            return """
            Usage: cmux close-window --window <id|ref|index> [--force]

            Close the specified window.

            Flags:
              --window <id|ref|index>   Window to close (required)
              --force                   Close even when live processes would be terminated

            Example:
              cmux close-window --window 0
              cmux close-window --window window:1
            """
        case "resize-window":
            return """
            Usage: cmux resize-window --window <id|ref|index> [--width <points>] [--height <points>]

            Resize a window, keeping its top-left corner fixed: height grows or shrinks
            downward, width rightward. Prints the resulting window frame size
            (title bar included). With neither --width nor --height it changes
            nothing and prints the current frame size. A height change is what
            drives the terminal's resize path, so this is how a test reproduces
            what a user does by dragging a window.

            Flags:
              --window <id|ref|index>   Window to resize (required)
              --width <points>          New frame width; unchanged if omitted
              --height <points>         New frame height; unchanged if omitted

            Example:
              cmux resize-window --window 0 --height 400
              cmux resize-window --window window:1 --width 1200 --height 900
              cmux resize-window --window 0        # read the current frame size
            """
        case "move-workspace-to-window":
            return """
            Usage: cmux move-workspace-to-window --workspace <id|ref|index> --window <id|ref|index>

            Move a workspace to a different window.

            Flags:
              --workspace <id|ref|index>   Workspace to move (required)
              --window <id|ref|index>      Target window (required)

            Example:
              cmux move-workspace-to-window --workspace workspace:2 --window window:1
            """
        case "move-surface":
            return """
            Usage: cmux move-surface [--surface <id|ref|index> | <id|ref|index>] [flags]

            Move a surface to a different pane, workspace, or window.

            Flags:
              --surface <id|ref|index>   Surface to move (required unless passed positionally)
              --pane <id|ref|index>      Target pane
              --workspace <id|ref|index> Target workspace
              --window <id|ref|index>    Target window
              --before <id|ref|index>    Place before this surface
              --before-surface <id|ref|index>
                                       Alias for --before
              --after <id|ref|index>     Place after this surface
              --after-surface <id|ref|index>
                                       Alias for --after
              --index <n>                Place at this index
              --focus <true|false>       Focus the surface after moving

            Example:
              cmux move-surface --surface surface:1 --workspace workspace:2
              cmux move-surface surface:1 --pane pane:2 --index 0
            """
        case "reorder-surface":
            return """
            Usage: cmux reorder-surface [--surface <id|ref|index> | <id|ref|index>] [flags]

            Reorder a surface within its pane.

            Flags:
              --surface <id|ref|index>   Surface to reorder (required unless passed positionally)
              --workspace <id|ref|index> Workspace context
              --window <id|ref|index>    Window context for refs and indexes
              --before <id|ref|index>    Place before this surface
              --before-surface <id|ref|index>
                                       Alias for --before
              --after <id|ref|index>     Place after this surface
              --after-surface <id|ref|index>
                                       Alias for --after
              --index <n>                Place at this index
              --focus <true|false>       Focus the surface after reordering

            Example:
              cmux reorder-surface --surface surface:1 --index 0
              cmux reorder-surface --surface surface:3 --after surface:1
            """
        case "reorder-workspace":
            return """
            Usage: cmux reorder-workspace [--workspace <id|ref|index> | <id|ref|index>] [flags]

            Reorder a workspace within its window.

            Flags:
              --workspace <id|ref|index>   Workspace to reorder (required unless passed positionally)
              --index <n>                  Place at this index
              --before <id|ref|index>      Place before this workspace
              --before-workspace <id|ref|index>
                                         Alias for --before
              --after <id|ref|index>       Place after this workspace
              --after-workspace <id|ref|index>
                                         Alias for --after
              --window <id|ref|index>      Window context
              --dry-run                    Print the resolved final index without applying

            Example:
              cmux reorder-workspace --workspace workspace:2 --index 0
              cmux reorder-workspace --workspace workspace:3 --after workspace:1
              cmux reorder-workspace --workspace workspace:2 --index 0 --dry-run
            """
        case "reorder-workspaces":
            return String(localized: "cli.help.reorderWorkspaces", defaultValue: """
            Usage: cmux reorder-workspaces --order <id|ref|index>,<id|ref|index>,... [flags]

            Reorder workspaces within a window as one atomic batch. The comma-separated
            order is the final leading order inside the pinned and unpinned groups;
            unmentioned workspaces keep their relative order after listed peers in the
            same group.

            Flags:
              --order <refs>                Comma-separated workspace refs to place first
              --window <id|ref|index>       Window context
              --dry-run                     Print the resolved final indexes without applying

            Example:
              cmux reorder-workspaces --order workspace:1,workspace:11,workspace:31
              cmux reorder-workspaces --order workspace:11,workspace:1 --dry-run
            """)
        case "simulate-sidebar-drag":
            return """
            Usage: cmux simulate-sidebar-drag --window <id|ref|index> --from <ws> --to <ws> [flags]

            Drive deterministic sidebar drag-state mutations against a DEBUG build of
            the app, intended for headless profiling under xctrace (see the profile-pr
            skill in cmuxterm-hq). Sets dragState.draggedTabId to --from, ticks
            dragState.dropIndicator across the rows between --from and --to over
            --duration-ms in --steps increments, then clears both. Does NOT commit a
            reorder. Only available in DEBUG builds.

            Flags:
              --window <id|ref|index>      Window context (required)
              --from <id|ref|index>        Workspace to mark as the dragged tab (required)
              --to <id|ref|index>          Final target neighbor row (required)
              --duration-ms <n>            Total simulation duration (default: 1000)
              --steps <n>                  Number of indicator updates (default: row count between from and to)

            Example:
              cmux simulate-sidebar-drag --window window:1 --from workspace:1 --to workspace:25 --duration-ms 2000
              cmux simulate-sidebar-drag --window window:1 --from workspace:1 --to workspace:25 --steps 120 --duration-ms 2000
            """
        case "workspace-action":
            return """
            Usage: cmux workspace-action --action <name> [flags]

            Perform workspace context-menu actions from CLI/socket.

            Actions:
              pin | unpin
              rename | clear-name
              set-description | clear-description
              move-up | move-down | move-top
              close-others | close-above | close-below
              mark-read | mark-unread
              set-color | clear-color

            Flags:
              --action <name>              Action name (required if not positional)
              --workspace <id|ref|index>   Target workspace (default: current/$CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes
              --title <text>               Title for rename
              --color <name|#hex>          Color for set-color (name or #RRGGBB hex)
              --description <text>         Description for set-description
              --force                      Close even when a live process would be killed

            Named colors:
              Red, Crimson, Orange, Amber, Olive, Green, Teal, Aqua,
              Blue, Navy, Indigo, Purple, Magenta, Rose, Brown, Charcoal

            Example:
              cmux workspace-action --workspace workspace:2 --action pin
              cmux workspace-action --action rename --title "infra"
              cmux workspace-action close-others
              cmux workspace-action --action set-color --color blue
              cmux workspace-action --action set-color --color "#C0392B"
              cmux workspace-action set-color Amber
              cmux workspace-action --action set-description --description "Ship checklist"
              cmux workspace-action --action set-description $'Ship checklist\n- verify build\n- post notes'
              cmux workspace-action clear-color
            """
        case "tab-action":
            return """
            Usage: cmux tab-action --action <name> [flags]

            Perform horizontal tab context-menu actions from CLI/socket.

            Actions:
              rename | clear-name
              close-left | close-right | close-others
              new-terminal-right | new-browser-right
              move-to-new-workspace
              reload | duplicate
              pin | unpin | mark-unread | toggle-full-width-tab

            Flags:
              --action <name>              Action name (required if not positional)
              --tab <id|ref|index>         Target tab (accepts tab:<n> or surface:<n>; default: $CMUX_TAB_ID, then $CMUX_SURFACE_ID, then focused tab)
              --surface <id|ref|index>     Alias for --tab (backward compatibility)
              --workspace <id|ref|index>   Workspace context (default: current/$CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace/tab refs and indexes
              --title <text>               Title for rename (or pass trailing title text)
              --url <url>                  Optional URL for new-browser-right
              --focus <true|false>         Focus the destination when supported (default: false for move-to-new-workspace)
              --force                      Close even when a live process would be killed

            Example:
              cmux tab-action --tab tab:3 --action pin
              cmux tab-action --action close-right
              cmux tab-action --tab tab:2 --action move-to-new-workspace
              cmux tab-action --tab tab:2 --action rename --title "build logs"
            """
        case "move-tab-to-new-workspace", "detach-tab":
            return Self.moveTabToNewWorkspaceCommandHelp
        case "rename-tab":
            return """
            Usage: cmux rename-tab [--workspace <id|ref|index>] [--tab <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--] <title>

            Compatibility alias for tab-action rename.

            Resolution order for target tab:
            1) --tab
            2) --surface
            3) $CMUX_TAB_ID / $CMUX_SURFACE_ID
            4) currently focused tab (optionally within --workspace)

            Flags:
              --workspace <id|ref|index>   Workspace context (default: current/$CMUX_WORKSPACE_ID)
              --tab <id|ref|index>         Tab target (supports tab:<n> or surface:<n>)
              --surface <id|ref|index>     Alias for --tab
              --window <id|ref|index>      Window context for workspace/tab refs and indexes
              --title <text>         Explicit title (or use trailing positional title)

            Examples:
              cmux rename-tab "build logs"
              cmux rename-tab --tab tab:3 "staging server"
              cmux rename-tab --workspace workspace:2 --surface surface:5 --title "agent run"
            """
        case "new-workspace":
            return """
            Usage: cmux new-workspace [--name <title>] [--description <text>] [--cwd <path>] [--command <text>] [--env KEY=VALUE]... [--env-file <path>]... [--layout <json>] [--window <id|ref|index>] [--focus <true|false>] [--group <id|ref>] [--group-placement afterCurrent|top|end] [--group-reference <workspace>]

            Create a new workspace in the caller's window.

            Flags:
              --name <title>       Set a custom name for the new workspace
              --description <text> Set a custom description for the new workspace
              --cwd <path>         Set the working directory for the new workspace
              --command <text>     \(initialCommandDescription)
              --env KEY=VALUE      Set a workspace environment variable. Repeatable.
                                   Reserved CMUX_* variables cannot be overridden.
              --env-file <path>    Load KEY=VALUE lines from a file. Repeatable.
              --layout <json>      Create workspace with a predefined split layout.
                                   Layout surfaces define their own commands.
              --window <id|ref|index> Target window (default: caller's window)
              --focus <true|false> Focus the new workspace (default: false)
              --group <id|ref>     Add the new workspace to a workspace group
              --group-placement afterCurrent|top|end Placement within --group (default: top)
              --group-reference <workspace> Reference workspace for afterCurrent placement

            Example:
              cmux new-workspace
              cmux new-workspace --name "Build Server"
              cmux new-workspace --name "Launch" --description "Ship checklist"
              cmux new-workspace --cwd ~/projects/myapp
              cmux new-workspace --cwd . --command "npm test"
              cmux new-workspace --name "Dev" --layout '{"direction":"horizontal","split":0.5,"children":[{"pane":{"surfaces":[{"type":"terminal","command":"vim"}]}},{"pane":{"surfaces":[{"type":"terminal","command":"npm run start"}]}}]}'
            """
        case "list-workspaces":
            return """
            Usage: cmux list-workspaces [--window <id|ref|index>]

            List workspaces in a window.

            Flags:
              --window <id|ref|index>   Target window (default: caller/current window)

            Example:
              cmux list-workspaces
            """
        case "workspace":
            return "Usage: cmux workspace <list|create|select|close|rename>"
        case "layout":
            return Self.layoutHelpText()
        case "workspace-group":
            let createSafety = String(
                localized: "cli.workspaceGroup.help.createSafety",
                defaultValue: "Omitting --from creates an anchor-only group without capturing live workspaces."
            )
            let identitySafety = String(
                localized: "cli.workspaceGroup.help.identitySafety",
                defaultValue: "Pass --idempotency-key (or --external-id) to make retries and concurrent creates return one group."
            )
            let anchorCleanup = String(
                localized: "cli.workspaceGroup.help.anchorCleanup",
                defaultValue: "Use --remove-generated-anchor only for an anchor-only group whose anchor was created by cmux."
            )
            let deleteSafety = String(
                localized: "cli.workspaceGroup.help.deleteSafety",
                defaultValue: "Dissolve a group, preserving all members"
            )
            let destructiveDelete = String(
                localized: "cli.workspaceGroup.help.destructiveDelete",
                defaultValue: "Delete the group AND close every member workspace. Explicitly destructive."
            )
            let overview = String(
                localized: "cli.workspaceGroup.help.overview",
                defaultValue: "Manage collapsible workspace groups in the sidebar. Each group is owned by an \"anchor\" workspace; the group header IS the anchor's sidebar representation. Closing the anchor closes only that workspace and promotes the group's next member to be the new anchor, so the group and its other members stay intact. When the anchor is the group's only workspace, the group is removed."
            )
            return """
            Usage: cmux workspace-group <subcommand> [flags]

            \(overview)

            Subcommands:
              list [--json]
              create [--name <name>] [--cwd <path>] [--from <id>,<id>...]
                                        [--idempotency-key <key> | --external-id <id>]
                                        \(createSafety)
                                        \(identitySafety)
              ungroup <group> [--remove-generated-anchor]
                                        Dissolve a group, preserving all members
                                        \(anchorCleanup)
              delete <group>            \(deleteSafety)
              delete <group> --close-workspaces
                                        \(destructiveDelete)
              rename <group> --name <new>
              collapse <group>
              expand <group>
              pin <group>
              unpin <group>
              add --group <group> --workspace <ws>
              remove --workspace <ws>
              set-anchor --group <group> --workspace <ws>
              new-workspace <group> [--placement afterCurrent|top|end]
                                        Create a new workspace in the group.
                                        Placement resolves first from per-cwd
                                        cmux.json `newWorkspacePlacement`, then
                                        from the global default. The default is
                                        afterCurrent; without an active
                                        in-group reference it behaves like top.
              set-color <group> [--hex #RRGGBB]
              set-icon <group> [--symbol <sf-symbol>]
              move <group> --to-index <n> | --before <group> | --after <group>
              focus <group>             Focus the group's anchor workspace

            <group> accepts a UUID or a workspace_group:N ref printed by `list`.

            All commands honor --json. Default keyboard shortcut for creating
            a group from the sidebar multi-selection is Cmd+Shift+G; rebind
            via Settings → Keyboard.
            """
        case "ssh":
            return Self.sshCommandUsage
        case "mosh":
            return Self.moshCommandUsage
        case "mosh-tmux":
            return Self.moshTmuxCommandUsage
        case "ssh-tmux":
            let help = String(localized: "cli.help.ssh-tmux", defaultValue: """
            Usage: cmux ssh-tmux <destination> [--port <n>] [--identity <path>] [--name <title>]
                                 [--transport ssh|et] [--transport-port <n>] [--broker <name>] [--no-focus]

            Mirror a remote host's tmux sessions into the current window's sidebar over
            SSH tmux control mode (tmux -CC). Each session becomes a workspace, each
            window a tab, and each multi-pane window a native split. Requires the
            "Remote tmux" beta setting.

            If the host needs interactive authentication (password, host-key confirmation,
            MFA, or a security-key touch), cmux runs ssh inline in this terminal so you can
            authenticate, then mirrors the sessions over the shared SSH connection. Hosts
            that authenticate non-interactively (ssh-agent / key in ~/.ssh/config) mirror
            with no prompt. ~/.ssh/config aliases and their IdentityFile/ProxyJump/Port settings are honored.

            Flags:
              --port <n>            SSH port
              --identity <path>     SSH identity file path
              --name <title>        Set the mirrored workspace's local display title. This is
                                    cosmetic only: it does not rename the remote tmux session.
                                    Applies to the first newly-mirrored session when the host
                                    has more than one.
              --transport <name>    ssh (default) or et. et carries the control stream over EternalTerminal, which reconnects on its own after a network change
              --transport-port <n>  Port the transport connects to: sshd's for ssh, etserver's for et (default 22 for ssh, 2022 for et)
              --broker <name>       Reach the host through a broker declared under remoteTmux.brokers in cmux.json (a named entry, not a command)
              --no-focus            Do not select the mirror workspace or focus its window

            Example:
              cmux ssh-tmux dev@my-host
              cmux ssh-tmux dev@my-host --port 2222 --identity ~/.ssh/id_ed25519
              cmux ssh-tmux dev@my-host --name "prod db"
              cmux ssh-tmux dev@my-host --transport et --transport-port 8080
              cmux ssh-tmux my-host --transport et --broker corp
            """)
            let newWindowHelp = String(
                localized: "cli.help.ssh-tmux.newWindow",
                defaultValue: """
                Additional flag:
                  --new-window        Open the mirror in a dedicated new window
                """
            )
            let helperPathHelp = String(
                localized: "cli.help.ssh-tmux.helperPath",
                defaultValue: "--transport-helper-path <path>  Absolute path to etterminal on the remote host (direct ET only). Omit to use ET's PATH lookup; a broker supplies its own helper path."
            )
            let socketNameHelp = String(
                localized: "cli.help.ssh-tmux.socketName",
                defaultValue: """
                --socket-name <name>  Mirror the tmux server started with tmux -L <name> instead of the default server. Each socket name is its own connection, so two windows can mirror two servers on one host. Names are 1-64 ASCII letters, digits, '.', '_' or '-', and cannot start with '-' or be '.' or '..'.
                  cmux ssh-tmux dev@my-host --socket-name alpha
                """,
                bundle: CLIExecutableLocator.enclosingAppBundle() ?? .main
            )
            return "\(help)\n\n\(newWindowHelp)\n\n\(helperPathHelp)\n\n\(socketNameHelp)\n\n\(Self.openFocusFlagsHelp)"
        case "local-tmux", "tmux", "local-zellij":
            return "Removed in cmuxlite."
        case "ssh-session-list":
            return """
            Usage: cmux ssh-session-list [--workspace <id|ref|index> | --all-workspaces]

            List persisted cmux ssh PTY sessions for a remote workspace.

            Flags:
              --workspace <id|ref|index>  Target workspace (default: $CMUX_WORKSPACE_ID)
              --all-workspaces            List sessions in every active remote workspace

            Example:
              cmux ssh-session-list
              cmux ssh-session-list --workspace workspace:2
              cmux ssh-session-list --all-workspaces
            """
        case "ssh-session-attach":
            return """
            Usage: cmux ssh-session-attach --session-id <id> [flags]

            Open a terminal surface attached to a persisted cmux ssh PTY session.

            Flags:
              --workspace <id|ref|index>  Target workspace (default: $CMUX_WORKSPACE_ID/current)
              --session-id <id>           Persisted SSH PTY session ID
              --pane <id|ref|index>       Target pane for a new surface
              --split <left|right|up|down> Create a new split instead of a surface
              --surface <id|ref|index>    Source surface for --split
              --focus <true|false>        Focus the attached surface (default: true)

            Example:
              cmux ssh-session-attach --session-id ssh-abc
              cmux ssh-session-attach --workspace workspace:2 --session-id ssh-abc --split right
            """
        case "ssh-session-cleanup":
            return """
            Usage: cmux ssh-session-cleanup [--workspace <id|ref|index> | --all-workspaces] (--session-id <id> | --all)

            Close persisted cmux ssh PTY sessions for a remote workspace.

            Flags:
              --workspace <id|ref|index>  Target workspace (default: $CMUX_WORKSPACE_ID)
              --all-workspaces            Target every active remote workspace
              --session-id <id>           Close one PTY session
              --all                       Close every persisted PTY session in the target scope

            Example:
              cmux ssh-session-cleanup --session-id ssh-abc
              cmux ssh-session-cleanup --workspace workspace:2 --all
              cmux ssh-session-cleanup --all-workspaces --all
            """
        case "remote-daemon-status":
            return """
            Usage: cmux remote-daemon-status [--os <darwin|linux>] [--arch <arm64|amd64>]

            Show the embedded cmuxd-remote release manifest, local cache status, checksum verification state,
            and the GitHub attestation verification command for a target platform.

            Example:
              cmux remote-daemon-status
              cmux remote-daemon-status --os linux --arch arm64
            """
        case "new-split":
            return """
            Usage: cmux new-split <left|right|up|down> [flags]

            Split the current pane in the given direction.

            Flags:
              --workspace <id|ref>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref>     Surface to split from (default: $CMUX_SURFACE_ID)
              --panel <id|ref>       Alias for --surface
              --window <id|ref|index>
                                      Window context for workspace/surface refs and indexes
              --command <text>     \(initialCommandDescription)
              --focus <true|false>   Focus the new split (default: false)

            Example:
              cmux new-split right
              cmux new-split down --workspace workspace:1
            """
        case "list-panes":
            return """
            Usage: cmux list-panes [--workspace <id|ref|index>] [--window <id|ref|index>]

            List panes in a workspace.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux list-panes
              cmux list-panes --workspace workspace:2
            """
        case "list-pane-surfaces":
            return """
            Usage: cmux list-pane-surfaces [--workspace <id|ref|index>] [--pane <id|ref|index>] [--window <id|ref|index>]

            List surfaces in a pane.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --pane <id|ref|index>        Restrict to a specific pane (default: focused pane)
              --window <id|ref|index>      Window context for workspace/pane refs and indexes

            Example:
              cmux list-pane-surfaces
              cmux list-pane-surfaces --workspace workspace:2 --pane pane:1
            """
        case "glaeda":
            return Self.glaedaUsage
        case "current":
            return CurrentCommand.usage
        case "tree":
            return """
            Usage: cmux tree [flags]

            Print the hierarchy of windows, workspaces, panes, and surfaces.

            Flags:
              --all                         Include all windows (default: current window only)
              --workspace <id|ref|index>   Show only one workspace
              --window <id|ref|index>      Show one window
              --json                        Structured JSON output

            Output:
              Text mode prints a box-drawing tree with markers:
              - ◀ active (true focused window/workspace/pane/surface path)
              - ◀ here (caller surface where `cmux tree` was invoked)
              - workspace [selected]
              - pane [focused]
              - surface [selected]
              Browser surfaces also include their current URL.

            Example:
              cmux tree
              cmux tree --all
              cmux tree --window window:2
              cmux tree --workspace workspace:2
              cmux --json tree --all
            """
        case "top":
            return """
            Usage: cmux top [flags]

            Print CPU and RAM usage by cmux window, workspace, pane, surface, status tag, and browser webview.

            Flags:
              --all                         Include all windows (default: current window only)
              --workspace <id|ref|index>   Show only one workspace
              --window <id|ref|index>      Show one window
              --processes                  Include process trees under windows, surfaces, webviews, and tags
              --sort <cpu|mem|proc>         Sort sibling rows by CPU, memory, or process count
              --flat                        Print independent rows for shell sorting
              --format <tree|tsv>           Text output format (tsv implies --flat)
              --json                        Structured JSON output

            Output:
              CPU comes from macOS process accounting and can exceed 100% across cores.
              Memory is summed from macOS physical footprint across the unique process IDs attributed to each tree node.
              Browser webviews are attributed through their WebKit content process PID.
              TSV columns are: cpu_percent, memory_bytes, process_count, kind, ref, parent_ref, title.

            Example:
              cmux top
              cmux top --all
              cmux top --window window:2
              cmux top --sort cpu
              cmux top --format tsv | sort -t $'\\t' -nrk1,1
              cmux top --workspace workspace:2 --processes
              cmux --json top --all
            """
        case "memory":
            return String(localized: "cli.help.memory", defaultValue: """
            Usage: cmux memory [flags]

            Diagnose cmux app memory separately from recursive terminal child-process RSS.

            Flags:
              --all                         Include all windows (default: current window only)
              --workspace <id|ref|index>   Limit workspace context for attribution labels
              --groups <count>              Number of child command groups to show (default: 12)
              --json                        Structured JSON output

            Output:
              App footprint is the direct cmux process physical footprint from macOS process accounting.
              Child RSS is recursive resident memory for descendants of the cmux app process,
              grouped by command name and attributed back to workspace, pane, and surface when known.

            Example:
              cmux memory
              cmux memory --groups 20
              cmux --json memory --all
            """)
        case "focus-pane":
            return """
            Usage: cmux focus-pane [--pane <id|ref|index> | <id|ref|index>] [flags]

            Focus the specified pane.

            Flags:
              --pane <id|ref|index>       Pane to focus (required unless passed positionally)
              --workspace <id|ref|index>  Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>     Window context for workspace/pane refs and indexes

            Example:
              cmux focus-pane --pane pane:2
              cmux focus-pane pane:1
              cmux focus-pane --pane pane:1 --workspace workspace:2
            """
        case "new-pane":
            return """
            Usage: cmux new-pane [flags]

            Create a new pane in the workspace.

            Flags:
              --type <terminal|browser|simulator|chief>
                                                  Pane type (default: terminal)
              --direction <left|right|up|down>    Split direction (default: right)
              --placement <workspace|dock>        Target container (default: workspace).
                                                  dock splits the right-sidebar Dock.
              --workspace <id|ref|index>          Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>             Window context for workspace refs and indexes
              --url <url>                         URL for browser panes
              \(String(localized: "cli.newPane.help.profileDescription", defaultValue: "--profile <name|uuid>                Browser profile name or UUID"))
              --command <text>                     \(initialCommandDescription)
              --focus <true|false>                Focus the new pane (default: false)

            Example:
              cmux new-pane
              cmux new-pane --type browser --direction down --url https://example.com
              cmux new-pane --type simulator --direction right
              cmux new-pane --type chief --direction right
              cmux new-pane --type browser --placement dock --url https://example.com
            """
        case "new-surface":
            return """
            Usage: cmux new-surface [flags]

            Create a new surface (tab) in a pane.

            Flags:
              --type <terminal|browser|simulator|agent-session|chief>
                                          Surface type (default: terminal)
              --pane <id|ref|index>       Target pane
              --placement <workspace|dock>  Target container (default: workspace).
                                           dock adds the surface to the right-sidebar Dock
                                           (terminal and browser only).
              --workspace <id|ref|index>  Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>     Window context for workspace/pane refs and indexes
              --url <url>                 URL for browser surfaces
              \(String(localized: "cli.newSurface.help.profileDescription", defaultValue: "--profile <name|uuid>       Browser profile name or UUID"))
              --provider <codex|claude|opencode>
                                           Provider for agent-session surfaces (default: codex)
              --renderer <react|solid>    Renderer for agent-session surfaces (default: react)
              --working-directory <path>   Working directory for terminal and agent surfaces
              --command <text>             \(initialCommandDescription)
              --focus <true|false>        Focus the new surface (default: false)

            Example:
              cmux new-surface
              cmux new-surface --type browser --pane pane:1 --url https://example.com
              cmux new-surface --type browser --pane pane:1 --url https://example.com --profile work
              cmux new-surface --type simulator --pane pane:1 --focus true
              cmux new-surface --type agent-session --provider claude --renderer solid --focus true
              cmux new-surface --type browser --placement dock --url https://example.com
            """
        case "close-surface":
            return """
            Usage: cmux close-surface [flags]

            Close a surface. Defaults to the focused surface if none specified.

            Flags:
              --surface <id|ref|index>    Surface to close (default: $CMUX_SURFACE_ID)
              --panel <id|ref|index>      Alias for --surface
              --workspace <id|ref|index>  Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>     Window context for workspace/surface refs and indexes
              --force                     Close even when a live process would be killed

            Example:
              cmux close-surface
              cmux close-surface --surface surface:3
            """
        case "drag-surface-to-split":
            return """
            Usage: cmux drag-surface-to-split --surface <id|ref|index> <left|right|up|down> [flags]

            Drag a surface into a new split in the given direction.

            Flags:
              --surface <id|ref|index>     Surface to drag (required)
              --panel <id|ref|index>       Alias for --surface
              --workspace <id|ref|index>   Workspace context for ref/index resolution
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
              --focus <true|false>         Focus the split-off surface (default: false)

            Example:
              cmux drag-surface-to-split --surface surface:1 right
              cmux drag-surface-to-split --panel surface:2 down
            """
        case "split-off":
            return """
            Usage: cmux split-off --surface <id|ref|index> <left|right|up|down> [flags]

            Move an existing surface into a new split without changing focus by default.

            Flags:
              --surface <id|ref|index>     Surface to move (required)
              --panel <id|ref|index>       Alias for --surface
              --workspace <id|ref|index>   Workspace context for ref/index resolution
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
              --focus <true|false>         Focus the split-off surface (default: false)

            Example:
              cmux split-off --surface surface:1 right
              cmux split-off --workspace workspace:2 --surface surface:4 down
            """
        case "refresh-surfaces":
            return """
            Usage: cmux refresh-surfaces

            Refresh surface snapshots for the focused workspace.
            """
        case "reload-config":
            return """
            Usage: cmux reload-config

            Run the same configuration reload as the Reload Configuration shortcut.
            This reloads Ghostty config, re-reads ~/.config/cmux/cmux.json, and refreshes terminals.

            Example:
              cmux reload-config
            """
        case "surface-health":
            return """
            Usage: cmux surface-health [--workspace <id|ref|index>] [--window <id|ref|index>]

            List health details for surfaces in a workspace.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux surface-health
              cmux surface-health --workspace workspace:2
            """
        case "surface", "surface-resume":
            return CMUXDiffViewerLocalization.string(
                "cli.surface.usage",
                defaultValue: """
            Usage: cmux surface ls [<machine>|local] [--refresh] [--json]
                   cmux surface open <resource> [--workspace <id|ref|index>] [--pane <id|ref>] [--left|--right|--up|--down|--tab] [--new] [--focus|--no-focus]
                   cmux surface new-terminal --machine <id|local> [--cwd <dir>] [--name <name>] [--remote-workspace <ws_…>] [--workspace <id|ref|index>] [--no-open] [--focus|--no-focus] [-- <command...>]
                   cmux surface new-display --machine <cloud-id> [--workspace <id|ref|index>] [--no-open] [--focus|--no-focus] [--json]
                   cmux surface resume set [flags] -- <argv...>
                   cmux surface resume set [flags] --shell <command>
                   cmux surface resume show [--json] [flags]
                   cmux surface resume get [--json] [flags]
                   cmux surface resume clear [flags]
                   cmux surface size|participants [--surface <id|ref|index>] [--json]
                   cmux surface size-policy <latest|smallest|largest|priority|fixed> [--cols <n> --rows <n>] [--surface <id|ref|index>]
                   cmux surface size-to-me|disconnect-others [--surface <id|ref|index>]
                   cmux surface size-counts <true|false|auto> [--participant <id>] [--surface <id|ref|index>]
                   cmux surface disconnect-participant <participant-id> [--surface <id|ref|index>]

            ls / open / new-terminal / new-display: the surface catalog. Terminals, VNC screens and browsers
            on This Mac and on every cloud machine are resources (`<machine>/<kind>/<key>`,
            e.g. local/terminal/<uuid>, vivid-newt/terminal/term_2f9c…, vivid-newt/display/display:1,
            vivid-newt/browser/port:3000); panes project them. `open` reuses the pane already
            showing a resource unless --new; --pane with a side splits that pane on that side,
            --tab adds a tab to it. A local terminal moves to the destination (it is shown once).
            `new-terminal` creates a terminal on the machine (cloud: in its cmux-tui session).
            `new-display` creates a new VNC display on a cloud machine and opens it in the
            selected workspace unless `--no-open` is passed.
            `cmux vm tree` prints the same catalog.

            resume: attach restart command metadata to a terminal surface.
            Public CLI bindings are stored for inspection and manual restore.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Surface context (default: $CMUX_SURFACE_ID)
              --window <id|ref|index>      Window context for workspace and surface refs/indexes
              --cwd <path>             Working directory for restore (default: $PWD)
              --name <name>            Display name for the binding
              --kind <kind>            Binding kind, for example agent or tmux
              --checkpoint <id>        Provider checkpoint or session id
              --checkpoint-id <id>     Same as --checkpoint and takes precedence
              --source <source>        Binding source label

            Examples:
              cmux surface resume set --kind tmux --shell "tmux attach -t work"
              cmux surface resume set --kind opencode --checkpoint ses_123 -- opencode --session ses_123
              cmux surface resume show --json
            """
            )
        case "debug-terminals":
            return """
            Usage: cmux debug-terminals

            Print live Ghostty terminal runtime metadata across all windows and workspaces.
            Intended for debugging stray or detached terminal views.
            """
        case "trigger-flash":
            return """
            Usage: cmux trigger-flash [--workspace <id|ref|index>] [--surface <id|ref|index>] [--panel <id|ref|index>] [--window <id|ref|index>]

            Trigger the unread flash indicator for a surface.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Target surface (default: $CMUX_SURFACE_ID)
              --panel <id|ref|index>       Alias for --surface
              --window <id|ref|index>      Window context for workspace/surface refs and indexes

            Example:
              cmux trigger-flash
              cmux trigger-flash --workspace workspace:2 --surface surface:3
            """
        case "list-panels":
            return """
            Usage: cmux list-panels [--workspace <id|ref|index>] [--window <id|ref|index>]

            List surfaces (panels) in a workspace.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux list-panels
              cmux list-panels --workspace workspace:2
            """
        case "focus-panel":
            return """
            Usage: cmux focus-panel --panel <id|ref|index> [--workspace <id|ref|index>] [--window <id|ref|index>]

            Focus a specific panel (surface).

            Flags:
              --panel <id|ref|index>       Panel/surface to focus (required)
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace/panel refs and indexes

            Example:
              cmux focus-panel --panel surface:2
              cmux focus-panel --panel surface:5 --workspace workspace:2
            """
        case "close-workspace":
            return """
            Usage: cmux close-workspace --workspace <id|ref|index> [--window <id|ref|index>]

            Close the specified workspace.

            Flags:
              --workspace <id|ref|index>   Workspace to close (required)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux close-workspace --workspace workspace:2
            """
        case "select-workspace":
            return """
            Usage: cmux select-workspace --workspace <id|ref|index> [--window <id|ref|index>]

            Select (switch to) the specified workspace.

            Flags:
              --workspace <id|ref|index>   Workspace to select (required)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux select-workspace --workspace workspace:2
              cmux select-workspace --workspace 0
            """
        case "rename-workspace", "rename-window":
            return """
            Usage: cmux rename-workspace [--workspace <id|ref|index>] [--window <id|ref|index>] [--] <title>

            Rename a workspace. Defaults to the current workspace.
            tmux-compatible alias: rename-window

            Flags:
              --workspace <id|ref|index>   Workspace to rename (default: current/$CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux rename-workspace "backend logs"
              cmux rename-window --workspace workspace:2 "agent run"
            """
        case "current-workspace":
            return """
            Usage: cmux current-workspace [--window <id|ref|index>]

            Print the selected workspace ID for a window.
            """
        case "capture-pane":
            return """
            Usage: cmux capture-pane [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--scrollback] [--lines <n>]

            tmux-compatible alias for reading terminal text from a pane.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Surface context (default: $CMUX_SURFACE_ID)
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
              --scrollback           Include scrollback
              --lines <n>            Return only the last N lines (implies --scrollback)

            Example:
              cmux capture-pane --workspace workspace:2 --surface surface:1 --scrollback --lines 200
            """
        case "resize-pane":
            return """
            Usage: cmux resize-pane [--pane <id|ref|index>] [--workspace <id|ref|index>] [--window <id|ref|index>] [-L|-R|-U|-D] [--amount <n>]

            tmux-compatible pane resize command.

            Flags:
              --pane <id|ref|index>        Pane to resize (default: focused pane)
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace/pane refs and indexes
              -L|-R|-U|-D            Direction (default: -R)
              --amount <n>           Resize amount (default: 1)
            """
        case "pipe-pane":
            return """
            Usage: cmux pipe-pane [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--command <shell-command> | <shell-command>]

            Capture pane text and pipe it to a shell command via stdin.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Surface context (default: focused surface)
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
              --command <command>    Shell command to run (or pass as trailing text)
            """
        case "wait-for":
            return String(localized: "cli.help.wait-for", defaultValue: """
            Usage: cmux wait-for [-S|--signal|-L|-U] <name> [--timeout <seconds>]

            Wait for or signal a named synchronization token, or lock/unlock it.

            Flags:
              -S, --signal           Signal the token instead of waiting
              -L                     Take the token's lock, waiting up to the timeout
              -U                     Release the token's lock
              --timeout <seconds>    Wait timeout (default: 30)
            """)
        case "swap-pane":
            return """
            Usage: cmux swap-pane --pane <id|ref|index> --target-pane <id|ref|index> [--workspace <id|ref|index>] [--window <id|ref|index>] [--focus <true|false>]

            Swap two panes.

            Flags:
              --pane <id|ref|index>         Source pane (required)
              --target-pane <id|ref|index>  Target pane (required)
              --workspace <id|ref|index>    Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>       Window context for workspace/pane refs and indexes
              --focus <true|false>    Focus the target pane after swapping (default: false)
            """
        case "break-pane":
            return """
            Usage: cmux break-pane [--workspace <id|ref|index>] [--pane <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--focus <true|false>] [--no-focus]

            Move a pane/surface out into its own pane context.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --pane <id|ref|index>        Source pane
              --surface <id|ref|index>     Source surface
              --window <id|ref|index>      Window context for workspace/pane/surface refs and indexes
              --focus <true|false>   Focus the result (default: false)
              --no-focus             Compatibility alias for --focus false
            """
        case "join-pane":
            return """
            Usage: cmux join-pane --target-pane <id|ref|index> [--workspace <id|ref|index>] [--pane <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--focus <true|false>] [--no-focus]

            Join a pane/surface into another pane.

            Flags:
              --target-pane <id|ref|index>  Target pane (required)
              --workspace <id|ref|index>    Workspace context (default: $CMUX_WORKSPACE_ID)
              --pane <id|ref|index>         Source pane
              --surface <id|ref|index>      Source surface
              --window <id|ref|index>       Window context for workspace/pane/surface refs and indexes
              --focus <true|false>    Focus the result (default: false)
              --no-focus              Compatibility alias for --focus false
            """
        case "next-window", "previous-window", "last-window":
            return """
            Usage: cmux \(command) [--window <id|ref|index>]

            Switch workspace selection (next/previous/last) in a window.
            """
        case "last-pane":
            return """
            Usage: cmux last-pane [--workspace <id|ref|index>] [--window <id|ref|index>]

            Focus the previously focused pane in a workspace.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes
            """
        case "find-window":
            return """
            Usage: cmux find-window [--window <id|ref|index>] [--content] [--select] [query]

            Find workspaces by title (and optionally terminal content).

            Flags:
              --window <id|ref|index>   Search/select within one window
              --content                 Search terminal content in addition to workspace titles
              --select                  Select the first match
            """
        case "clear-history":
            return """
            Usage: cmux clear-history [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>]

            Clear terminal scrollback history.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Surface context (default: focused surface)
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
            """
        case "set-hook":
            return """
            Usage: cmux set-hook [--list] [--unset <event>] | <event> <command>

            Manage tmux-compat hook definitions.

            Flags:
              --list            List configured hooks
              --unset <event>   Remove a hook by event name
            """
        case "popup":
            return """
            Usage: cmux popup

            tmux compatibility placeholder. This command is currently not supported.
            """
        case "bind-key", "unbind-key", "copy-mode":
            return """
            Usage: cmux \(command)

            tmux compatibility placeholder. This command is currently not supported.
            """
        case "set-buffer":
            return """
            Usage: cmux set-buffer [--name <name>] [--] [<text> | -]

            Save text into a named tmux-compat buffer, exactly as given. With no text argument, or with -, the text is read from stdin.

            Flags:
              --name <name>   Buffer name (default: default)
            """
        case "paste-buffer":
            return """
            Usage: cmux paste-buffer [--name <name>] [--bracketed] [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>]

            Paste a named tmux-compat buffer into a surface.

            Flags:
              --name <name>         Buffer name (default: default)
              --bracketed           Deliver the buffer as one bracketed paste, like Cmd+V, instead of keystrokes
              --workspace <id|ref|index>  Workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>    Surface context (default: focused surface)
              --window <id|ref|index>     Window context for workspace/surface refs and indexes
            """
        case "list-buffers":
            return """
            Usage: cmux list-buffers

            List tmux-compat buffers.
            """
        case "respawn-pane":
            return """
            Usage: cmux respawn-pane [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--command <cmd> | <cmd>]

            Send a command (or default shell restart command) to a surface.

            Flags:
              --workspace <id|ref|index>   Workspace context (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Surface context (default: focused surface)
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
              --command <cmd>        Command text (or pass trailing command text)
            """
        case "display-message":
            return """
            Usage: cmux display-message [-p|--print] <text>

            Print text (or show it via notification bridge in parity mode).

            Flags:
              -p, --print   Print to stdout only
            """
        case "read-selection":
            return Self.readSelectionHelp
        case "read-screen":
            return Self.readScreenHelp
        case "record":
            return Self.recordHelp
        case "shot", "screenshot":
            return Self.shotHelp
        case "paste":
            return Self.pasteHelp
        case "send":
            return Self.sendHelp
        case "send-key":
            return """
            Usage: cmux send-key [flags] [--] <key>

            Send a key event to a terminal surface.

            Flags:
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Target surface (default: $CMUX_SURFACE_ID)
              --window <id|ref|index>      Window context for workspace/surface refs and indexes
              --force                      Send even into an open dialog

            Example:
              cmux send-key enter
              cmux send-key --surface surface:2 ctrl+c
            """
        case "send-panel":
            return """
            Usage: cmux send-panel --panel <id|ref|index> [flags] [--] <text>

            Send text to a specific panel (surface). Escape sequences: \\n and \\r send Enter, \\t sends Tab.

            Flags:
              --panel <id|ref|index>       Target panel (required)
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace/panel refs and indexes
              --force                      Send even over a draft or into an open dialog

            Example:
              cmux send-panel --panel surface:2 "echo hello\\n"
            """
        case "send-key-panel":
            return """
            Usage: cmux send-key-panel --panel <id|ref|index> [flags] [--] <key>

            Send a key event to a specific panel (surface).

            Flags:
              --panel <id|ref|index>       Target panel (required)
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace/panel refs and indexes
              --force                      Send even into an open dialog

            Example:
              cmux send-key-panel --panel surface:2 enter
              cmux send-key-panel --panel surface:2 ctrl+c
            """
        case "notify":
            return String(localized: "cli.help.notify", defaultValue: """
                Usage: cmux notify [flags]

                Send a notification to a workspace/surface, or clear that resolved target with --clear.

                Flags:
                  --title <text>         Notification title (default: "Notification")
                  --subtitle <text>      Notification subtitle
                  --body <text>          Notification body
                  --reply                Allow a free-text inline reply
                  --desktop <true|false> Post a native macOS banner (default: true). false keeps the entry in the Notifications panel, sidebar badge and pane ring without a banner
                  --clear                Clear notifications for the resolved caller/target instead of posting
                  --workspace <id|ref|index>   Target workspace, except explicit surface UUIDs resolve globally
                  --surface <id|ref|index>     Target surface (refs/indexes use workspace/window context)
                  --window <id|ref|index>      Window context for workspace/surface refs and indexes
                  --json                 Print the response payload as JSON
                  --id-format <mode>     refs, uuids, or both for human-readable ids

                The response includes the created notification id. Use cmux dismiss-notification --id <uuid|notification:<uuid>>, cmux list-notifications, or cmux clear-notifications to manage notifications.
                --desktop sets the notification's desktop effect before notification hooks run; hooks can still override it. It has no effect with --clear.

                Example:
                  cmux notify --title "Build done" --body "All tests passed"
                  cmux notify --title "Error" --subtitle "test.swift" --body "Line 42: syntax error"
                  cmux notify --surface <uuid> --title "Build done"
                  cmux notify --title "Deploy finished" --desktop false
                  cmux notify --clear
                """)
        case "list-notifications":
            return """
            Usage: cmux list-notifications

            List queued notifications.
            """
        case "dismiss-notification":
            return String(localized: "cli.help.dismissNotification", defaultValue: """
            Usage: cmux dismiss-notification (--id <uuid> | --all-read)

            Remove one notification, or remove every already-read notification.

            Flags:
              --id <uuid|notification:<uuid>>  Notification id or notify handle to remove
              --all-read            Remove every already-read notification
              --json                Print JSON
              --id-format <mode>    refs, uuids, or both
            """)
        case "mark-notification-read":
            return String(localized: "cli.help.markNotificationRead", defaultValue: """
            Usage: cmux mark-notification-read (--id <uuid> | --workspace <id|ref|index> [--surface <id|ref|index>] [--window <id|ref|index>] | --all)

            Mark notifications read without opening them. Exactly one selector is required.

            Flags:
              --id <uuid>           Mark one notification read
              --workspace <id|ref|index>  Mark notifications for a workspace
              --surface <id|ref|index>    Narrow --workspace to one surface
              --window <id|ref|index>     Window context for workspace/surface refs and indexes
              --all                 Mark every notification read
              --json                Print JSON
              --id-format <mode>    refs, uuids, or both
            """)
        case "open-notification":
            return String(localized: "cli.help.openNotification", defaultValue: """
            Usage: cmux open-notification --id <uuid>

            Focus the notification's workspace and surface, then mark the row read.

            Flags:
              --id <uuid>           Notification id to open
              --json                Print JSON
              --id-format <mode>    refs, uuids, or both
            """)
        case "jump-to-unread":
            return String(localized: "cli.help.jumpToUnread", defaultValue: """
            Usage: cmux jump-to-unread

            Focus the latest unread notification, matching the Notifications page action.

            Flags:
              --json                Print JSON
              --id-format <mode>    refs, uuids, or both
            """)
        case "jump-to-last-prompt":
            return String(localized: "cli.help.jumpToLastPrompt", defaultValue: """
            Usage: cmux jump-to-last-prompt

            Focus the surface where you last submitted a prompt to a coding agent, switching workspace and window as needed. With --json, opened is false when there is none.

            Flags:
              --json                Print JSON
              --id-format <mode>    refs, uuids, or both
            """)
        case "clear-notifications":
            return String(localized: "cli.help.clearNotifications", defaultValue: """
            Usage: cmux clear-notifications [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>]

            Clear all queued notifications, or scope the clear to a workspace and surface.

            Flags:
              --workspace <id|ref|index>   Workspace to clear
              --surface <id|ref|index>     Narrow the clear to one surface
              --window <id|ref|index>      Window context for workspace/surface refs
            """)
        case "set-status":
            return String(localized: "cli.help.setStatus", defaultValue: """
            Usage: cmux set-status <key> <value> [flags]

            Set a sidebar status entry for a workspace. Status entries appear as
            pills in the sidebar tab row. Use a unique key so different tools
            (e.g. "claude_code", "build") can manage their own entries.

            Flags:
              --icon <name>          Icon name (e.g. "sparkle", "hammer")
              --color <#hex>         Pill color (e.g. "#ff9500")
                                     "#4C8DFF" draws as the cmux accent (app.accentColor)
              --priority <n>         Sort priority; higher appears first (default: 0)
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux set-status build "compiling" --icon hammer --color "#ff9500" --priority 80
              cmux set-status deploy "v1.2.3" --workspace workspace:2
            """)
        case "clear-status":
            return """
            Usage: cmux clear-status <key> [flags]

            Remove a sidebar status entry by key.

            Flags:
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux clear-status build
            """
        case "list-status":
            return """
            Usage: cmux list-status [flags]

            List all sidebar status entries for a workspace.

            Flags:
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux list-status
              cmux list-status --workspace workspace:2
            """
        case "set-progress":
            return """
            Usage: cmux set-progress <0.0-1.0> [flags]

            Set a progress bar in the sidebar for a workspace.

            Flags:
              --label <text>         Label shown next to the progress bar
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux set-progress 0.5 --label "Building..."
              cmux set-progress 1.0 --label "Done"
            """
        case "clear-progress":
            return """
            Usage: cmux clear-progress [flags]

            Clear the sidebar progress bar for a workspace.

            Flags:
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux clear-progress
            """
        case "log":
            return """
            Usage: cmux log [flags] [--] <message>

            Append a log entry to the sidebar for a workspace.

            Flags:
              --level <level>        Log level: info, progress, success, warning, error (default: info)
              --source <name>        Source label (e.g. "build", "test")
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux log "Build started"
              cmux log --level error --source build "Compilation failed"
              cmux log --level success -- "All 42 tests passed"
            """
        case "clear-log":
            return """
            Usage: cmux clear-log [flags]

            Clear all sidebar log entries for a workspace.

            Flags:
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux clear-log
            """
        case "list-log":
            return """
            Usage: cmux list-log [flags]

            List sidebar log entries for a workspace.

            Flags:
              --limit <n>            Show only the last N entries
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux list-log
              cmux list-log --limit 5
            """
        case "sidebar-state":
            return """
            Usage: cmux sidebar-state [flags]

            Dump all sidebar metadata for a workspace (cwd, git branch, ports,
            status entries, progress, log entries).

            Flags:
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --window <id|ref|index>      Window context for workspace refs and indexes

            Example:
              cmux sidebar-state
              cmux sidebar-state --workspace workspace:2
            """
        case "pr":
            return Self.pullRequestUsage
        case "left-sidebar":
            return String(localized: "cli.leftSidebar.usage", defaultValue: """
            Usage: cmux left-sidebar <command> [flags]

            Control the left (workspace) sidebar from the CLI.

            Commands:
              toggle                         Toggle left sidebar visibility
              show                           Show the left sidebar
              hide                           Hide the left sidebar
              focus                          Show the left sidebar and focus its workspace list
              mode                           Print {"visible":bool}

            Flags:
              --workspace <id|ref|index>     Target the window containing a workspace
              --window <id|ref|index>        Target a window

            Only focus moves keyboard focus or brings the window forward.

            Examples:
              cmux left-sidebar hide
              cmux left-sidebar show --window window:2
              cmux left-sidebar mode
            """)
        case "right-sidebar":
            return String(localized: "cli.rightSidebar.usage", defaultValue: """
            Usage: cmux right-sidebar <command> [flags]

            Control the right sidebar from the CLI.

            Commands:
              toggle                         Toggle right sidebar visibility
              show                           Show the right sidebar
              hide                           Hide the right sidebar
              focus                          Focus the current right sidebar mode
              set <files|find|vault|sessions|feed|dock|cloud|devices|custom> [sidebar-name]
                                             Show, switch mode, and focus. `custom`
                                             renders a JS/Swift sidebar from
                                             ~/.config/cmux/sidebars as a right panel;
                                             the optional name picks which one.
              mode                           Print {"visible":bool,"mode":string}
              files|find|vault|sessions|feed|dock|cloud|devices|custom
                                             Alias for show + set + focus

            Flags:
              --workspace <id|ref|index>     Target the window containing a workspace
              --window <id|ref|index>        Target a window
              --no-focus                     With set, switch mode without moving focus

            Examples:
              cmux right-sidebar toggle
              cmux right-sidebar set find
              cmux right-sidebar set custom panel-info
              cmux right-sidebar mode
            """)
        case "sidebar":
            return String(localized: "cli.sidebar.usage", defaultValue: """
            Usage: cmux sidebar <templates|try|new|validate|reload|select|open> [name|--all] [--json]
            Validate, reload, select, or open custom sidebars from ~/.config/cmux/sidebars.
            Commands:
              templates [--json] List the curated built-in templates
              try <template>    Create a temporary preview file and show open/remove commands
              new <name> --from <template> [--force]
                                 Install an editable sidebar from a template
              validate [name]   Validate all custom sidebars, or one named sidebar
              reload [name]     Validate all sidebars, then reload every valid one
              select <name>     Activate one custom sidebar
              open <name>       Open one custom sidebar as a Bonsplit pane
            """)
        case "set-app-focus":
            return """
            Usage: cmux set-app-focus <active|inactive|clear>

            Override app focus state for notification routing tests.

            Example:
              cmux set-app-focus inactive
              cmux set-app-focus clear
            """
        case "simulate-app-active":
            return """
            Usage: cmux simulate-app-active

            Trigger the app-active handler used by notification focus tests.
            """
        case "claude-hook":
            return """
            Usage: cmux claude-hook <session-start|active|stop|idle|notification|notify|prompt-submit> [flags]

            Hook for Claude Code integration. Reads JSON from stdin.

            Subcommands:
              session-start   Signal that a Claude session has started
              active          Alias for session-start
              stop            Signal that a Claude session has stopped
              idle            Alias for stop
              notification    Forward a Claude notification
              notify          Alias for notification
              prompt-submit   Clear notification and set Running on user prompt

            Flags:
              --workspace <id|ref>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref>     Target surface (default: $CMUX_SURFACE_ID)

            Example:
              echo '{"session_id":"abc"}' | cmux claude-hook session-start
              echo '{}' | cmux claude-hook stop
            """
        case "codex":
            return """
            Usage: cmux codex <install-hooks|uninstall-hooks>

            Manage Codex CLI hooks integration.

            Subcommands:
              install-hooks     Install cmux hooks into ~/.codex/hooks.json
              uninstall-hooks   Remove cmux hooks from ~/.codex/hooks.json
            """
        case "open": return openSubcommandUsage()
        case "diff": return diffSubcommandUsage()
        case "markdown":
            return """
            Usage: cmux markdown open <path> [options]
                   cmux markdown <path>       (shorthand for 'open')

            Open a markdown file in a formatted viewer panel with live file watching.
            The file is rendered with rich formatting (headings, code blocks, tables,
            lists, blockquotes) and automatically updates when the file changes on disk.

            Options:
              --workspace <id|ref|index>   Target workspace (default: $CMUX_WORKSPACE_ID)
              --surface <id|ref|index>     Source surface to split from (default: focused surface)
              --window <id|ref|index>      Target window
              --direction <left|right|up|down>  Split direction (default: right)
              --focus <true|false>         Focus the markdown panel (default: false)

            Examples:
              cmux markdown open plan.md
              cmux markdown ~/project/CHANGELOG.md
              cmux markdown open ./docs/design.md --workspace 0
              cmux markdown open plan.md --direction down
            """
        default:
            return nil
        }
    }

    /// Dispatch help for a subcommand. Returns true if help was printed.
    private func dispatchSubcommandHelp(command: String, commandArgs: [String]) -> Bool {
        guard commandArgs.contains("--help") || commandArgs.contains("-h") else { return false }
        guard let text = subcommandUsage(command) else { return false }
        print("cmux \(command)")
        print("")
        print(text)
        return true
    }

    /// Escape and quote a string for safe embedding in a v1 socket command.
    /// The socket tokenizer treats `\` and `"` as special inside quoted strings,
    /// so both must be escaped before wrapping in double quotes. Newlines and
    /// carriage returns must also be escaped since the socket protocol uses
    /// newline as the message terminator.
    func socketQuote(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    /// Rejects arguments a command doesn't accept, before it contacts the app,
    /// so a typo can't fall through to a different request. A value option
    /// needs a value that isn't another `--` flag (`--name=value` works too);
    /// everything after `--` counts as a positional. Commands whose
    /// positionals are free text and that have no single-dash options pass
    /// `singleDashWordsArePositionals` so `-5C` stays text.
    func rejectUnexpectedArguments(
        _ args: [String],
        commandName: String,
        valueOptions: Set<String>,
        flags: Set<String> = [],
        maxPositionals: Int,
        singleDashWordsArePositionals: Bool = false
    ) throws {
        var positionals = 0
        var pastTerminator = false
        var index = 0
        while index < args.count {
            let arg = args[index]
            index += 1
            if !pastTerminator {
                if arg == "--" {
                    pastTerminator = true
                    continue
                }
                if arg.hasPrefix("--"), let equals = arg.firstIndex(of: "="),
                   valueOptions.contains(String(arg[..<equals])) {
                    if arg.index(after: equals) == arg.endIndex {
                        throw missingOptionValueError(String(arg[..<equals]), commandName: commandName)
                    }
                    continue
                }
                if valueOptions.contains(arg) {
                    guard index < args.count, !args[index].hasPrefix("--") else {
                        throw missingOptionValueError(arg, commandName: commandName)
                    }
                    index += 1
                    continue
                }
                if flags.contains(arg) {
                    continue
                }
                if arg.hasPrefix("--") || (!singleDashWordsArePositionals && arg.hasPrefix("-") && arg.count > 1) {
                    let name = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
                    throw CLIError(message: String.localizedStringWithFormat(
                        String(localized: "cli.arguments.error.unknownOption", defaultValue: "%1$@: unknown option %2$@"),
                        commandName,
                        name
                    ))
                }
            }
            positionals += 1
            if positionals > maxPositionals {
                throw CLIError(message: String.localizedStringWithFormat(
                    String(localized: "cli.arguments.error.unexpectedArgument", defaultValue: "%1$@: unexpected argument %2$@"),
                    commandName,
                    arg
                ))
            }
        }
    }

    func missingOptionValueError(_ option: String, commandName: String) -> CLIError {
        CLIError(message: String.localizedStringWithFormat(
            String(localized: "cli.arguments.error.missingValue", defaultValue: "%1$@: %2$@ requires a value"),
            commandName,
            option
        ))
    }

    func parseOption(_ args: [String], name: String) -> (String?, [String]) {
        var remaining: [String] = []
        var value: String?
        var skipNext = false
        var pastTerminator = false
        for (idx, arg) in args.enumerated() {
            if skipNext {
                skipNext = false
                continue
            }
            if arg == "--" {
                pastTerminator = true
                remaining.append(arg)
                continue
            }
            if !pastTerminator, arg.hasPrefix("\(name)=") {
                value = String(arg.dropFirst(name.count + 1))
                continue
            }
            if !pastTerminator, arg == name, idx + 1 < args.count {
                value = args[idx + 1]
                skipNext = true
                continue
            }
            remaining.append(arg)
        }
        return (value, remaining)
    }

    func parseBrowserProfileOption(_ args: [String]) throws -> (selector: String?, remaining: [String]) {
        var remaining: [String] = []
        var selector: String?
        var index = 0
        var pastTerminator = false
        while index < args.count {
            let arg = args[index]
            if pastTerminator || arg == "--" {
                pastTerminator = true
                remaining.append(arg)
                index += 1
                continue
            }
            if arg == "--profile" {
                guard index + 1 < args.count, !args[index + 1].hasPrefix("-") else {
                    throw CLIError(message: String(
                        localized: "cli.browser.profile.error.emptySelector",
                        defaultValue: "--profile requires a non-empty profile name or UUID"
                    ))
                }
                selector = args[index + 1]
                index += 2
                continue
            }
            if arg.hasPrefix("--profile=") {
                selector = String(arg.dropFirst("--profile=".count))
                index += 1
                continue
            }
            remaining.append(arg)
            index += 1
        }
        guard let selector else { return (nil, remaining) }
        let normalized = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw CLIError(message: String(
                localized: "cli.browser.profile.error.emptySelector",
                defaultValue: "--profile requires a non-empty profile name or UUID"
            ))
        }
        return (normalized, remaining)
    }

    func parseRepeatedOption(_ args: [String], name: String) -> ([String], [String]) {
        var remaining: [String] = []
        var values: [String] = []
        var skipNext = false
        var pastTerminator = false
        for (idx, arg) in args.enumerated() {
            if skipNext {
                skipNext = false
                continue
            }
            if arg == "--" {
                pastTerminator = true
                remaining.append(arg)
                continue
            }
            if !pastTerminator, arg == name, idx + 1 < args.count {
                values.append(args[idx + 1])
                skipNext = true
                continue
            }
            remaining.append(arg)
        }
        return (values, remaining)
    }

    func optionValue(_ args: [String], name: String) -> String? {
        for (index, arg) in args.enumerated() {
            if arg == "--" { return nil }
            if arg == name, index + 1 < args.count {
                return args[index + 1]
            }
            if arg.hasPrefix("\(name)=") {
                return String(arg.dropFirst(name.count + 1))
            }
        }
        return nil
    }

    func hasFlag(_ args: [String], name: String) -> Bool {
        args.contains(name)
    }

    /// The first bare positional argument, skipping flags and the values consumed by
    /// the named value-taking options.
    ///
    /// Commands that accept a selector either as `--workspace <ref>` or positionally
    /// used to fall back to `args.first`, which reads the literal `--index` as the
    /// selector for `cmux reorder-workspace --index 0` and hides the real mistake
    /// (no workspace was named at all).
    ///
    /// `--name=value` spellings are single tokens and are skipped by the flag branch.
    func firstPositionalArgument(_ args: [String], valueOptions: Set<String>) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                return index + 1 < args.count ? args[index + 1] : nil
            }
            if arg.hasPrefix("-") {
                index += valueOptions.contains(arg) ? 2 : 1
                continue
            }
            return arg
        }
        return nil
    }

    private func replaceToken(_ args: [String], from: String, to: String) -> [String] {
        args.map { $0 == from ? to : $0 }
    }

    /// Unescape CLI escape sequences to match legacy v1 send behavior.
    /// \n and \r → carriage return (Enter), \t → tab.
    private func unescapeSendText(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "\\n", with: "\r")
            .replacingOccurrences(of: "\\r", with: "\r")
            .replacingOccurrences(of: "\\t", with: "\t")
    }

    private func workspaceFromArgsOrEnv(_ args: [String], windowOverride: String? = nil) -> String? {
        if let explicit = optionValue(args, name: "--workspace") { return explicit }
        // When --window is explicitly targeted, don't fall back to env workspace from a different window
        if windowOverride != nil || optionValue(args, name: "--window") != nil { return nil }
        return ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"]
    }

    private func windowFromArgsOrOverride(_ args: [String], windowOverride: String? = nil) -> String? {
        optionValue(args, name: "--window") ?? windowOverride
    }

    func applyWindowOrCallerContext(to params: inout [String: Any], client: SocketClient, windowRaw: String?) throws {
        if let windowHandle = try normalizeWindowHandle(windowRaw, client: client) {
            params["window_id"] = windowHandle
            return
        }

        let env = ProcessInfo.processInfo.environment
        let workspaceHandle = try normalizeWorkspaceHandle(env["CMUX_WORKSPACE_ID"], client: client)
        if let workspaceHandle {
            params["workspace_id"] = workspaceHandle
        }
        let surfaceHandle = try normalizeSurfaceHandle(env["CMUX_SURFACE_ID"], client: client, workspaceHandle: workspaceHandle)
        if let surfaceHandle {
            params["surface_id"] = surfaceHandle
        }
    }

    private func currentWorkspaceId(windowHandle: String, client: SocketClient) throws -> String? {
        let payload = try client.sendV2(method: "workspace.current", params: ["window_id": windowHandle])
        let workspaceId = (payload["workspace_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let workspaceId, !workspaceId.isEmpty else { return nil }
        return workspaceId
    }

    private func requireCurrentWorkspaceId(
        windowHandle: String,
        client: SocketClient,
        command: String
    ) throws -> String {
        if let workspaceId = try currentWorkspaceId(windowHandle: windowHandle, client: client) {
            return workspaceId
        }
        let commandLabel = command.replacingOccurrences(of: "_", with: "-")
        throw CLIError(message: "\(commandLabel): targeted window has no current workspace. Select a workspace in that window or pass --workspace <id|ref|index>.")
    }

    private func forwardSidebarMetadataCommand(
        _ socketCommand: String,
        commandArgs: [String],
        client: SocketClient,
        windowOverride: String?
    ) throws -> String {
        func insertArgumentBeforeSeparator(_ value: String, into args: inout [String]) {
            if let separatorIndex = args.firstIndex(of: "--") {
                args.insert(value, at: separatorIndex)
            } else {
                args.append(value)
            }
        }

        var forwardedArgs: [String] = []
        var resolvedExplicitWorkspace = false
        var index = 0
        var parsingOptions = true
        let rawWindow = windowFromArgsOrOverride(commandArgs, windowOverride: windowOverride)
        let windowHandle = try normalizeWindowHandle(rawWindow, client: client)

        while index < commandArgs.count {
            let arg = commandArgs[index]
            if parsingOptions, arg == "--" {
                forwardedArgs.append(arg)
                parsingOptions = false
                index += 1
                continue
            }
            if parsingOptions, arg == "--workspace", index + 1 < commandArgs.count {
                let workspaceId = try resolveWorkspaceId(commandArgs[index + 1], client: client, windowHandle: windowHandle)
                forwardedArgs.append("--tab=\(workspaceId)")
                resolvedExplicitWorkspace = true
                index += 2
                continue
            }
            if parsingOptions, arg.hasPrefix("--workspace=") {
                let rawWorkspace = String(arg.dropFirst("--workspace=".count))
                let workspaceId = try resolveWorkspaceId(rawWorkspace, client: client, windowHandle: windowHandle)
                forwardedArgs.append("--tab=\(workspaceId)")
                resolvedExplicitWorkspace = true
                index += 1
                continue
            }
            if parsingOptions, arg == "--window", index + 1 < commandArgs.count {
                index += 2
                continue
            }
            if parsingOptions, arg.hasPrefix("--window=") {
                index += 1
                continue
            }
            forwardedArgs.append(arg)
            index += 1
        }

        if !resolvedExplicitWorkspace,
           let workspaceArg = workspaceFromArgsOrEnv(commandArgs, windowOverride: windowOverride) {
            let workspaceId = try resolveWorkspaceId(workspaceArg, client: client, windowHandle: windowHandle)
            insertArgumentBeforeSeparator("--tab=\(workspaceId)", into: &forwardedArgs)
        } else if !resolvedExplicitWorkspace,
                  let windowHandle {
            let workspaceId = try requireCurrentWorkspaceId(
                windowHandle: windowHandle,
                client: client,
                command: socketCommand
            )
            insertArgumentBeforeSeparator("--tab=\(workspaceId)", into: &forwardedArgs)
        }

        let command = ([socketCommand] + forwardedArgs)
            .map(shellQuote)
            .joined(separator: " ")
        return try sendV1Command(command, client: client)
    }

    private struct SidebarCLIArguments {
        let positional: [String]
        let workspace: String?
        let window: String?
        let noFocus: Bool
    }

    /// What differs between the sidebar commands in the shared flag parsing
    /// and forwarding below: the socket command name, whether `--no-focus` is
    /// accepted, and the sidebar's own error messages. Each sidebar command
    /// has one static value; checking the subcommand stays with each sidebar.
    private struct SidebarCLICommand {
        let socketCommand: String
        let acceptsNoFocus: Bool
        let workspaceRequiresValue: String
        let windowRequiresValue: String
        let unknownFlag: (String) -> String

        static var left: SidebarCLICommand {
            SidebarCLICommand(
                socketCommand: "left_sidebar",
                acceptsNoFocus: false,
                workspaceRequiresValue: String(localized: "cli.leftSidebar.error.workspaceRequiresValue", defaultValue: "left-sidebar: --workspace requires an id"),
                windowRequiresValue: String(localized: "cli.leftSidebar.error.windowRequiresValue", defaultValue: "left-sidebar: --window requires an id"),
                unknownFlag: { flag in
                    String(localized: "cli.leftSidebar.error.unknownFlag", defaultValue: "left-sidebar: unknown flag '\(flag)'")
                }
            )
        }

        static var right: SidebarCLICommand {
            SidebarCLICommand(
                socketCommand: "right_sidebar",
                acceptsNoFocus: true,
                workspaceRequiresValue: String(localized: "cli.rightSidebar.error.workspaceRequiresValue", defaultValue: "right-sidebar: --workspace requires an id"),
                windowRequiresValue: String(localized: "cli.rightSidebar.error.windowRequiresValue", defaultValue: "right-sidebar: --window requires an id"),
                unknownFlag: { flag in
                    String(localized: "cli.rightSidebar.error.unknownFlag", defaultValue: "right-sidebar: unknown flag '\(flag)'")
                }
            )
        }
    }

    private func forwardSidebarCommand(
        _ sidebar: SidebarCLICommand,
        commandArgs: [String],
        client: SocketClient,
        windowOverride: String?,
        socketArguments: (SidebarCLIArguments) throws -> [String]
    ) throws {
        let parsed = try parseSidebarCLIArguments(commandArgs, for: sidebar)
        let socketArgs = try socketArguments(parsed)
        let windowId = try resolveSidebarWindowId(parsed.window ?? windowOverride, client: client)
        let workspaceId = try resolveSidebarWorkspaceId(parsed.workspace, windowId: windowId, client: client)

        var forwardedArgs = socketArgs
        if let workspaceId {
            forwardedArgs.append("--tab=\(workspaceId)")
        }
        if let windowId {
            forwardedArgs.append("--window=\(windowId)")
        }

        let command = ([sidebar.socketCommand] + forwardedArgs)
            .map(shellQuote)
            .joined(separator: " ")
        let response = try sendV1Command(command, client: client)
        if parsed.positional.first?.lowercased() == "mode" {
            print(response)
        }
    }

    private func runSidebarTemplateCommand(
        commandArgs: [String],
        inheritedJSONOutput: Bool
    ) throws {
        var args = commandArgs
        var jsonOutput = inheritedJSONOutput
        args.removeAll { arg in
            guard arg == "--json" else { return false }
            jsonOutput = true
            return true
        }
        guard let action = args.first?.lowercased() else {
            throw CLIError(message: String(localized: "cli.sidebar.templates.missingCommand", defaultValue: "sidebar requires a subcommand: templates, try, new, validate, reload, select, or open"))
        }
        let remaining = Array(args.dropFirst())
        switch action {
        case "templates":
            guard remaining.isEmpty else {
                throw CLIError(message: String(localized: "cli.sidebar.templates.unexpectedArguments", defaultValue: "sidebar templates does not accept positional arguments"))
            }
            let catalog = CustomSidebarTemplateCatalog()
            if jsonOutput {
                let values = catalog.templates.map { descriptor in
                    [
                        "id": descriptor.id,
                        "name": Bundle.main.localizedString(forKey: descriptor.displayNameKey, value: descriptor.displayName, table: nil),
                        "description": Bundle.main.localizedString(forKey: descriptor.descriptionKey, value: descriptor.description, table: nil),
                        "kind": descriptor.kind.rawValue,
                        "file": descriptor.file,
                    ] as [String: Any]
                }
                print(jsonString(["templates": values]))
            } else {
                for descriptor in catalog.templates {
                    let name = Bundle.main.localizedString(forKey: descriptor.displayNameKey, value: descriptor.displayName, table: nil)
                    let description = Bundle.main.localizedString(forKey: descriptor.descriptionKey, value: descriptor.description, table: nil)
                    print("\(descriptor.id) - \(name) [\(descriptor.kind.rawValue)]")
                    print("  \(description)")
                }
            }
        case "try":
            guard let templateID = remaining.first, remaining.count == 1 else {
                throw CLIError(message: String(localized: "cli.sidebar.try.usage", defaultValue: "Usage: cmux sidebar try <template>"))
            }
            let previewName = "sidebar-preview-\(UUID().uuidString.prefix(8).lowercased())"
            let directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/cmux/sidebars", isDirectory: true)
            do {
                let path = try CustomSidebarTemplateInstaller().install(
                    name: previewName,
                    templateID: templateID,
                    directory: directory
                )
                let removeCommand = "rm -- \(shellQuote(path.path))"
                if jsonOutput {
                    print(jsonString(["name": previewName, "template": templateID, "path": path.path, "open": "cmux sidebar open \(previewName)", "remove": removeCommand]))
                } else {
                    print(String(format: String(localized: "cli.sidebar.try.created", defaultValue: "Created a temporary preview at %@ from %@."), path.path, templateID))
                    print(String(format: String(localized: "cli.sidebar.try.openHint", defaultValue: "Open it with: cmux sidebar open %@"), previewName))
                    print(String(format: String(localized: "cli.sidebar.try.revertHint", defaultValue: "Remove it when finished: %@"), removeCommand))
                }
            } catch CustomSidebarTemplateInstallError.unknownTemplate {
                throw CLIError(message: String(format: String(localized: "cli.sidebar.new.unknownTemplate", defaultValue: "Unknown sidebar template '%@'. Run cmux sidebar templates."), templateID))
            } catch {
                throw CLIError(message: String(localized: "cli.sidebar.new.writeFailed", defaultValue: "Could not create the sidebar file."))
            }
        case "new":
            guard let name = remaining.first else {
                throw CLIError(message: String(localized: "cli.sidebar.new.missingName", defaultValue: "sidebar new requires a kebab-case name"))
            }
            var templateID: String?
            var force = false
            var index = 1
            while index < remaining.count {
                switch remaining[index] {
                case "--from":
                    guard index + 1 < remaining.count else {
                        throw CLIError(message: String(localized: "cli.sidebar.new.missingTemplate", defaultValue: "sidebar new requires --from <template>"))
                    }
                    templateID = remaining[index + 1]
                    index += 2
                case "--force":
                    force = true
                    index += 1
                default:
                    throw CLIError(message: String(format: String(localized: "cli.sidebar.new.unknownArgument", defaultValue: "sidebar new received unexpected argument '%@'"), remaining[index]))
                }
            }
            guard let templateID else {
                throw CLIError(message: String(localized: "cli.sidebar.new.missingTemplate", defaultValue: "sidebar new requires --from <template>"))
            }
            let directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/cmux/sidebars", isDirectory: true)
            do {
                let path = try CustomSidebarTemplateInstaller().install(
                    name: name,
                    templateID: templateID,
                    directory: directory,
                    force: force
                )
                if jsonOutput {
                    print(jsonString(["name": name, "template": templateID, "path": path.path, "open": "cmux sidebar open \(name)"]))
                } else {
                    print(String(format: String(localized: "cli.sidebar.new.created", defaultValue: "Created %@ from %@."), path.path, templateID))
                    print(String(format: String(localized: "cli.sidebar.new.openHint", defaultValue: "Open it with: cmux sidebar open %@"), name))
                }
            } catch CustomSidebarTemplateInstallError.invalidName {
                throw CLIError(message: String(localized: "cli.sidebar.new.invalidName", defaultValue: "Sidebar name must be kebab-case and must not contain a path."))
            } catch CustomSidebarTemplateInstallError.unknownTemplate {
                throw CLIError(message: String(format: String(localized: "cli.sidebar.new.unknownTemplate", defaultValue: "Unknown sidebar template '%@'. Run cmux sidebar templates."), templateID))
            } catch CustomSidebarTemplateInstallError.alreadyExists {
                throw CLIError(message: String(format: String(localized: "cli.sidebar.new.alreadyExists", defaultValue: "Sidebar '%@' already exists. Use --force to overwrite it."), name))
            } catch {
                throw CLIError(message: String(localized: "cli.sidebar.new.writeFailed", defaultValue: "Could not create the sidebar file."))
            }
        default:
            throw CLIError(message: String(format: String(localized: "cli.sidebar.error.unknownCommand", defaultValue: "Unknown sidebar command '%@'"), action))
        }
    }

    private func runSidebarCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput inheritedJSONOutput: Bool,
        windowOverride: String?
    ) throws {
        var args = commandArgs
        var jsonOutput = inheritedJSONOutput
        var explicitAll = false
        args.removeAll { arg in
            if arg == "--json" {
                jsonOutput = true
                return true
            }
            if arg == "--all" {
                explicitAll = true
                return true
            }
            return false
        }

        guard let action = args.first?.lowercased() else {
            throw CLIError(
                message: String(localized: "cli.sidebar.error.missingCommand", defaultValue: "sidebar requires a subcommand: templates, try, new, validate, reload, select, or open")
            )
        }

        let remaining = Array(args.dropFirst())
        let method: String
        var params: [String: Any] = [:]

        switch action {
        case "templates", "try", "new":
            try runSidebarTemplateCommand(
                commandArgs: [action] + remaining,
                inheritedJSONOutput: jsonOutput
            )
            return

        case "validate", "reload":
            guard remaining.count <= 1 else {
                throw CLIError(
                    message: String(
                        format: String(
                            localized: "cli.sidebar.error.unexpectedArguments",
                            defaultValue: "sidebar %@ accepts at most one sidebar name"
                        ),
                        action
                    )
                )
            }
            guard !(explicitAll && !remaining.isEmpty) else {
                throw CLIError(
                    message: String(
                        format: String(
                            localized: "cli.sidebar.error.allWithName",
                            defaultValue: "sidebar %@: use either --all or a sidebar name, not both"
                        ),
                        action
                    )
                )
            }
            if let name = remaining.first { params["name"] = name }
            method = action == "validate" ? "sidebar.custom.validate" : "sidebar.custom.reload"

        case "select", "open":
            guard !explicitAll else {
                throw CLIError(
                    message: String(format: String(localized: "cli.sidebar.error.namedActionAll", defaultValue: "sidebar %@ does not support --all"), action)
                )
            }
            let nameArgs = action == "open" ? parseOption(parseOption(remaining, name: "--workspace").1, name: "--window").1 : remaining
            guard nameArgs.count == 1 else {
                throw CLIError(
                    message: String(format: String(localized: "cli.sidebar.error.namedActionRequiresName", defaultValue: "sidebar %@ requires one sidebar name"), action)
                )
            }
            params["name"] = nameArgs[0]
            if action == "open" {
                params["focus"] = true
                let winId = try normalizeWindowHandle(windowFromArgsOrOverride(remaining, windowOverride: windowOverride), client: client)
                if let winId { params["window_id"] = winId }
                let wsId = try normalizeWorkspaceHandle(workspaceFromArgsOrEnv(remaining, windowOverride: windowOverride), client: client, windowHandle: winId)
                if let wsId { params["workspace_id"] = wsId }
            }
            method = action == "select" ? "sidebar.custom.select" : "sidebar.custom.open"

        default:
            throw CLIError(
                message: String(
                    format: String(
                        localized: "cli.sidebar.error.unknownCommand",
                        defaultValue: "Unknown sidebar command '%@'"
                    ),
                    action
                )
            )
        }

        let payload = try client.sendV2(method: method, params: params)
        if jsonOutput {
            print(jsonString(payload))
        } else {
            printSidebarReport(payload, action: action)
        }

        let errorCount = intValue(payload["error_count"])
        if errorCount > 0 {
            exit(1)
        }
    }

    private func printSidebarReport(_ payload: [String: Any], action: String) {
        let sidebars = payload["sidebars"] as? [[String: Any]] ?? []
        if sidebars.isEmpty {
            print(String(localized: "cli.sidebar.noSidebars", defaultValue: "No custom sidebars found."))
        }
        for sidebar in sidebars {
            let name = (sidebar["name"] as? String) ?? "(unknown)"
            let path = (sidebar["path"] as? String) ?? ""
            let kind = (sidebar["kind"] as? String) ?? ""
            let ok = boolValue(sidebar["ok"])
            if ok {
                print(String(
                    format: String(localized: "cli.sidebar.report.ok", defaultValue: "OK %@ [%@] %@"),
                    name,
                    kind,
                    path
                ))
            } else {
                let error = (sidebar["error"] as? String) ?? String(localized: "cli.sidebar.unknownError", defaultValue: "Unknown error")
                print(String(
                    format: String(localized: "cli.sidebar.report.error", defaultValue: "ERROR %@ [%@] %@: %@"),
                    name,
                    kind,
                    path,
                    error
                ))
            }
        }

        let validCount = intValue(payload["valid_count"])
        let errorCount = intValue(payload["error_count"])
        if action == "reload" {
            let reloadedCount = intValue(payload["reloaded_count"])
            print(String(
                format: String(localized: "cli.sidebar.report.reloadSummary", defaultValue: "Reloaded %d valid sidebars. %d valid, %d invalid."),
                reloadedCount,
                validCount,
                errorCount
            ))
        } else if action == "select", let selectedName = payload["selected_name"] as? String {
            print(String(
                format: String(localized: "cli.sidebar.report.selected", defaultValue: "Selected %@."),
                selectedName
            ))
        } else if action == "open", let openedName = payload["opened_name"] as? String {
            let surface = (payload["surface_ref"] as? String) ?? (payload["surface_id"] as? String) ?? ""
            print(String(
                format: String(localized: "cli.sidebar.report.opened", defaultValue: "Opened %@ as pane %@."),
                openedName,
                surface
            ))
        } else {
            print(String(
                format: String(localized: "cli.sidebar.report.summary", defaultValue: "%d valid, %d invalid."),
                validCount,
                errorCount
            ))
        }
    }

    private func intValue(_ raw: Any?) -> Int {
        if let value = raw as? Int { return value }
        if let value = raw as? NSNumber { return value.intValue }
        if let value = raw as? String { return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
        return 0
    }

    private func boolValue(_ raw: Any?) -> Bool {
        if let value = raw as? Bool { return value }
        if let value = raw as? NSNumber { return value.boolValue }
        if let value = raw as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed == "true" || trimmed == "1" || trimmed == "yes"
        }
        return false
    }

    private func parseSidebarCLIArguments(
        _ args: [String],
        for sidebar: SidebarCLICommand
    ) throws -> SidebarCLIArguments {
        var positional: [String] = []
        var workspace: String?
        var window: String?
        var noFocus = false
        var index = 0

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--workspace":
                guard index + 1 < args.count else {
                    throw CLIError(message: sidebar.workspaceRequiresValue)
                }
                workspace = args[index + 1]
                index += 2
            case "--window":
                guard index + 1 < args.count else {
                    throw CLIError(message: sidebar.windowRequiresValue)
                }
                window = args[index + 1]
                index += 2
            case "--no-focus" where sidebar.acceptsNoFocus:
                noFocus = true
                index += 1
            default:
                if arg.hasPrefix("--workspace=") {
                    workspace = String(arg.dropFirst("--workspace=".count))
                    index += 1
                } else if arg.hasPrefix("--window=") {
                    window = String(arg.dropFirst("--window=".count))
                    index += 1
                } else if arg.hasPrefix("--") {
                    throw CLIError(message: sidebar.unknownFlag(arg))
                } else {
                    positional.append(arg)
                    index += 1
                }
            }
        }
        // A target flag with a blank value is a mistake, not "no target".
        if let workspace, workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError(message: sidebar.workspaceRequiresValue)
        }
        if let window, window.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError(message: sidebar.windowRequiresValue)
        }
        return SidebarCLIArguments(
            positional: positional,
            workspace: workspace,
            window: window,
            noFocus: noFocus
        )
    }
    /// The left sidebar has no modes, so the socket command is just the action.
    private func leftSidebarSocketArguments(from parsed: SidebarCLIArguments) throws -> [String] {
        guard let action = parsed.positional.first?.lowercased() else {
            throw CLIError(message: String(localized: "cli.leftSidebar.error.missingCommand", defaultValue: "left-sidebar requires a subcommand: toggle, show, hide, focus, or mode"))
        }
        guard ["toggle", "show", "hide", "focus", "mode"].contains(action) else {
            throw CLIError(message: String(localized: "cli.leftSidebar.error.unknownCommand", defaultValue: "Unknown left-sidebar command '\(action)'"))
        }
        guard parsed.positional.count == 1 else {
            throw CLIError(message: String(localized: "cli.leftSidebar.error.unexpectedArguments", defaultValue: "left-sidebar \(action) received unexpected arguments"))
        }
        return [action]
    }

    private func rightSidebarSocketArguments(from parsed: SidebarCLIArguments) throws -> [String] {
        guard let action = parsed.positional.first?.lowercased() else {
            throw CLIError(message: String(localized: "cli.rightSidebar.error.missingCommand", defaultValue: "right-sidebar requires a subcommand"))
        }

        switch action {
        case "toggle", "show", "hide", "focus", "mode":
            guard parsed.positional.count == 1 else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.unexpectedArguments", defaultValue: "right-sidebar \(action) received unexpected arguments"))
            }
            guard !parsed.noFocus else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.noFocusOnlySet", defaultValue: "right-sidebar: --no-focus is only valid with set"))
            }
            return [action]

        case "set":
            guard parsed.positional.count == 2 || parsed.positional.count == 3 else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.setRequiresMode", defaultValue: "right-sidebar set requires a mode: files, find, vault, sessions, feed, dock, cloud, devices, or custom [sidebar-name]"))
            }
            let mode = parsed.positional[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isRightSidebarCLIMode(mode) else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.unknownMode", defaultValue: "Unknown right-sidebar mode '\(parsed.positional[1])'"))
            }
            let normalized = normalizedRightSidebarCLIArgument(mode)
            let isCustom = normalized == "custom" || normalized == "custom-sidebar"
            guard parsed.positional.count == 2 || isCustom else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.unexpectedArguments", defaultValue: "right-sidebar \(action) received unexpected arguments"))
            }
            var args = ["set", normalized]
            if parsed.positional.count == 3 {
                args.append(parsed.positional[2])
            }
            if parsed.noFocus {
                args.append("--no-focus")
            }
            return args

        case "files", "find", "vault", "sessions", "feed", "dock", "cloud", "machines", "devices", "custom", "custom-sidebar":
            guard parsed.positional.count == 1 else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.unexpectedArguments", defaultValue: "right-sidebar \(action) received unexpected arguments"))
            }
            guard !parsed.noFocus else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.noFocusOnlySet", defaultValue: "right-sidebar: --no-focus is only valid with set"))
            }
            return ["set", normalizedRightSidebarCLIArgument(action)]

        default:
            let rawAction = parsed.positional[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard parsed.positional.count == 1, isRightSidebarCLIMode(rawAction) else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.unknownCommand", defaultValue: "Unknown right-sidebar command '\(action)'"))
            }
            guard !parsed.noFocus else {
                throw CLIError(message: String(localized: "cli.rightSidebar.error.noFocusOnlySet", defaultValue: "right-sidebar: --no-focus is only valid with set"))
            }
            return ["set", normalizedRightSidebarCLIArgument(rawAction)]
        }
    }

    private func resolveSidebarWindowId(_ raw: String?, client: SocketClient) throws -> String? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else { return nil }
        return try resolvedSidebarHandleID(
            normalized,
            expectedRefKind: "window",
            invalidMessage: String(localized: "cli.rightSidebar.error.invalidWindow", defaultValue: "Invalid window handle: \(normalized)"),
            missingRefMessage: String(localized: "cli.rightSidebar.error.windowRefNotFound", defaultValue: "Window ref not found"),
            listMethod: "window.list",
            listKey: "windows",
            client: client
        )
    }

    private func resolveSidebarWorkspaceId(
        _ raw: String?,
        windowId: String?,
        client: SocketClient
    ) throws -> String? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else { return nil }
        var params: [String: Any] = [:]
        if let windowId {
            params["window_id"] = windowId
        }
        return try resolvedSidebarHandleID(
            normalized,
            expectedRefKind: "workspace",
            invalidMessage: String(localized: "cli.rightSidebar.error.invalidWorkspace", defaultValue: "Invalid workspace handle: \(normalized)"),
            missingRefMessage: String(localized: "cli.rightSidebar.error.workspaceRefNotFound", defaultValue: "Workspace ref not found"),
            listMethod: "workspace.list",
            listKey: "workspaces",
            listParams: params,
            client: client
        )
    }

    private func resolvedSidebarHandleID(
        _ handle: String,
        expectedRefKind: String,
        invalidMessage: String,
        missingRefMessage: String,
        listMethod: String,
        listKey: String,
        listParams: [String: Any] = [:],
        client: SocketClient
    ) throws -> String {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if isUUID(trimmed) { return trimmed }
        let refIndex: Int?
        if isHandleRef(trimmed) {
            let pieces = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count == 2, pieces[0].lowercased() == expectedRefKind else {
                throw CLIError(message: invalidMessage)
            }
            refIndex = Int(pieces[1])
        } else {
            refIndex = Int(trimmed)
        }

        let listed = try client.sendV2(method: listMethod, params: listParams)
        let items = listed[listKey] as? [[String: Any]] ?? []
        for item in items {
            guard let id = item["id"] as? String else { continue }
            if id == trimmed ||
                (item["ref"] as? String) == trimmed ||
                (refIndex != nil && intFromAny(item["index"]) == refIndex) {
                return id
            }
        }
        throw CLIError(message: missingRefMessage)
    }

    /// Pick the display handle for an item dict based on --id-format.
    private func textHandle(_ item: [String: Any], idFormat: CLIIDFormat) -> String {
        let ref = item["ref"] as? String
        let id = item["id"] as? String
        switch idFormat {
        case .refs:  return ref ?? id ?? "?"
        case .uuids: return id ?? ref ?? "?"
        case .both:  return [ref, id].compactMap({ $0 }).joined(separator: " ")
        }
    }

    func v2JumpToLastPromptSummary(_ payload: [String: Any], idFormat: CLIIDFormat) -> String {
        guard (payload["opened"] as? Bool) != false else {
            return String(localized: "cli.jumpToLastPrompt.noTarget", defaultValue: "No prompt target")
        }
        return v2OKSummary(payload, idFormat: idFormat)
    }

    func v2OKSummary(_ payload: [String: Any], idFormat: CLIIDFormat, kinds: [String] = ["surface", "workspace"]) -> String {
        var parts = ["OK"]
        for kind in kinds {
            if let handle = formatHandle(payload, kind: kind, idFormat: idFormat) {
                parts.append(handle)
            }
        }
        return parts.joined(separator: " ")
    }

    /// Human-readable result for notification creation. Notifications do not
    /// participate in the workspace/surface handle registry, so their default
    /// ref-shaped display is the explicit `notification:<uuid>` handle while
    /// JSON retains the additive `id` field unchanged.
    func v2NotificationSummary(_ payload: [String: Any], idFormat: CLIIDFormat) -> String {
        let okText = String(localized: "common.ok", defaultValue: "OK")
        guard let id = payload["id"] as? String, !id.isEmpty else { return okText }
        let ref = (payload["notification_ref"] as? String) ?? "notification:\(id)"
        let handle: String
        switch idFormat {
        case .refs:
            handle = ref
        case .uuids:
            handle = id
        case .both:
            handle = "\(ref) (\(id))"
        }
        return "\(okText) \(handle)"
    }

    /// Accept the human ref-shaped notification handle emitted by `notify` in
    /// addition to the UUID accepted by the socket protocol.
    private func normalizedNotificationIDArgument(_ raw: String) -> String {
        let prefix = "notification:"
        guard raw.lowercased().hasPrefix(prefix) else { return raw }
        return String(raw.dropFirst(prefix.count))
    }

    /// Summary for send verbs: annotates delivery that was queued behind a
    /// pending terminal runtime spawn instead of written to a live PTY, so a
    /// queued send is distinguishable from a delivered one (#9769).
    func v2SendSummary(_ payload: [String: Any], idFormat: CLIIDFormat) -> String {
        let summary = v2OKSummary(payload, idFormat: idFormat)
        guard (payload["queued"] as? Bool) == true else { return summary }
        let suffix = String(
            localized: "cli.send.queuedSuffix",
            defaultValue: "queued (terminal starting; input will be sent when its PTY is ready)"
        )
        return "\(summary) \(suffix)"
    }

    /// Summary for remote-tmux creations whose pane or window arrives asynchronously.
    func v2CreationSummary(_ payload: [String: Any], idFormat: CLIIDFormat, kinds: [String] = ["surface", "workspace"]) -> String {
        guard (payload["accepted"] as? Bool) == true else {
            return v2OKSummary(payload, idFormat: idFormat, kinds: kinds)
        }
        var parts = ["OK", "accepted"]
        if let handle = formatHandle(payload, kind: "workspace", idFormat: idFormat) {
            parts.append(handle)
        }
        parts.append((payload["remote_tmux_operation"] as? String) == "new-window"
            ? String(localized: "cli.creation.remoteTmux.newWindow", defaultValue: "(routed to remote tmux; the new window arrives asynchronously)")
            : String(localized: "cli.creation.remoteTmux.newPane", defaultValue: "(routed to remote tmux; the new pane arrives asynchronously)"))
        return parts.joined(separator: " ")
    }

    private struct TreeCommandOptions {
        let includeAllWindows: Bool
        let workspaceHandle: String?
        let windowHandle: String?
        let jsonOutput: Bool
    }

    private struct TopCommandOptions {
        let includeAllWindows: Bool
        let workspaceHandle: String?
        let windowHandle: String?
        let jsonOutput: Bool
        let showProcesses: Bool
        let sortKey: TopSortKey?
        let textFormat: TopTextFormat
        let requestedFlatOutput: Bool
        let requestedFormat: Bool
    }

    private struct TreePath {
        let windowHandle: String?
        let workspaceHandle: String?
        let paneHandle: String?
        let surfaceHandle: String?
    }

    private func runTreeCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        preserveStableWorkspaceIDs: Bool
    ) throws {
        let options = try parseTreeCommandOptions(commandArgs)
        let payload = try buildTreePayload(options: options, client: client)
        if jsonOutput || options.jsonOutput {
            print(jsonString(formatWorkspaceInspectionIDs(
                payload,
                mode: idFormat,
                preserveStableIDs: preserveStableWorkspaceIDs
            )))
        } else {
            let windows = payload["windows"] as? [[String: Any]] ?? []
            print(renderTreeText(windows: windows, idFormat: idFormat))
        }
    }

    private func parseTreeCommandOptions(_ args: [String]) throws -> TreeCommandOptions {
        let (workspaceOpt, rem0) = parseOption(args, name: "--workspace")
        if rem0.contains("--workspace") {
            throw CLIError(message: "tree requires --workspace <id|ref|index>")
        }
        let (windowOpt, rem1) = parseOption(rem0, name: "--window")
        if rem1.contains("--window") {
            throw CLIError(message: "tree requires --window <id|ref|index>")
        }

        var includeAll = false
        var jsonOutput = false
        var remaining: [String] = []
        for arg in rem1 {
            if arg == "--all" {
                includeAll = true
                continue
            }
            if arg == "--json" {
                jsonOutput = true
                continue
            }
            remaining.append(arg)
        }

        if let unknown = remaining.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: "tree: unknown flag '\(unknown)'. Known flags: --all --workspace <id|ref|index> --window <id|ref|index> --json")
        }
        if let extra = remaining.first {
            throw CLIError(message: "tree: unexpected argument '\(extra)'")
        }

        return TreeCommandOptions(includeAllWindows: includeAll, workspaceHandle: workspaceOpt, windowHandle: windowOpt, jsonOutput: jsonOutput)
    }

    private func runTopCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        preserveStableWorkspaceIDs: Bool
    ) throws {
        let options = try parseTopCommandOptions(commandArgs)
        let structuredOutput = jsonOutput || options.jsonOutput
        if structuredOutput, options.sortKey != nil {
            throw CLIError(message: "top: --sort is only supported for text output; use --json to sort structured data externally")
        }
        if structuredOutput, options.requestedFlatOutput || options.requestedFormat {
            throw CLIError(message: "top: --flat and --format are only supported for text output")
        }
        let payload = try buildTopPayload(options: options, client: client)
        if structuredOutput {
            print(jsonString(formatWorkspaceInspectionIDs(
                payload,
                mode: idFormat,
                preserveStableIDs: preserveStableWorkspaceIDs
            )))
        } else {
            switch options.textFormat {
            case .tree:
                print(renderTopText(
                    payload: payload,
                    idFormat: idFormat,
                    showProcesses: options.showProcesses,
                    sortKey: options.sortKey
                ))
            case .tsv:
                print(renderTopFlatTSV(
                    payload: payload,
                    idFormat: idFormat,
                    showProcesses: options.showProcesses,
                    sortKey: options.sortKey
                ))
            }
        }
    }

    private func parseTopCommandOptions(_ args: [String]) throws -> TopCommandOptions {
        let (workspaceOpt, rem0) = parseOption(args, name: "--workspace")
        if rem0.contains("--workspace") {
            throw CLIError(message: "top requires --workspace <id|ref|index>")
        }
        let (windowOpt, rem1) = parseOption(rem0, name: "--window")
        if rem1.contains("--window") {
            throw CLIError(message: "top requires --window <id|ref|index>")
        }
        let (sortOpt, rem2) = parseOption(rem1, name: "--sort")
        if rem2.contains("--sort") {
            throw CLIError(message: "top requires --sort <cpu|mem|proc>")
        }
        let (formatOpt, rem3) = parseOption(rem2, name: "--format")
        if rem3.contains("--format") {
            throw CLIError(message: "top requires --format <tree|tsv>")
        }

        var includeAll = false
        var jsonOutput = false
        var showProcesses = false
        var flatOutput = false
        var remaining: [String] = []
        for arg in rem3 {
            if arg == "--all" {
                includeAll = true
                continue
            }
            if arg == "--json" {
                jsonOutput = true
                continue
            }
            if arg == "--processes" {
                showProcesses = true
                continue
            }
            if arg == "--flat" {
                flatOutput = true
                continue
            }
            remaining.append(arg)
        }

        if let unknown = remaining.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: "top: unknown flag '\(unknown)'. Known flags: --all --workspace <id|ref|index> --window <id|ref|index> --processes --sort <cpu|mem|proc> --flat --format <tree|tsv> --json")
        }
        if let extra = remaining.first {
            throw CLIError(message: "top: unexpected argument '\(extra)'")
        }
        let format = try parseTopTextFormat(formatOpt)
        if flatOutput, format == .tree {
            throw CLIError(message: "top: --flat requires --format tsv or no --format")
        }

        return TopCommandOptions(
            includeAllWindows: includeAll,
            workspaceHandle: workspaceOpt,
            windowHandle: windowOpt,
            jsonOutput: jsonOutput,
            showProcesses: showProcesses,
            sortKey: try parseTopSortKey(sortOpt),
            textFormat: format ?? (flatOutput ? .tsv : .tree),
            requestedFlatOutput: flatOutput,
            requestedFormat: formatOpt != nil
        )
    }

    private func parseTopSortKey(_ raw: String?) throws -> TopSortKey? {
        guard let raw else { return nil }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "cpu", "cpu%":
            return .cpu
        case "rss", "mem", "memory", "ram":
            return .memory
        case "proc", "process", "processes", "count":
            return .proc
        default:
            throw CLIError(message: "top: invalid --sort value '\(raw)'. Use cpu, mem, or proc")
        }
    }

    private func parseTopTextFormat(_ raw: String?) throws -> TopTextFormat? {
        guard let raw else { return nil }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "tree":
            return .tree
        case "tsv", "tab", "tabs":
            return .tsv
        default:
            throw CLIError(message: "top: invalid --format value '\(raw)'. Use tree or tsv")
        }
    }

    private func buildTopPayload(
        options: TopCommandOptions,
        client: SocketClient,
        responseTimeout: TimeInterval? = nil
    ) throws -> [String: Any] {
        var params: [String: Any] = [
            "all_windows": options.includeAllWindows,
            "include_processes": options.showProcesses
        ]
        let windowHandle = try normalizeWindowHandle(options.windowHandle, client: client)
        if options.includeAllWindows, windowHandle != nil {
            throw CLIError(message: "top: --window cannot be combined with --all")
        }
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        if let workspaceRaw = options.workspaceHandle {
            guard let workspaceHandle = try normalizeWorkspaceHandle(workspaceRaw, client: client, windowHandle: windowHandle) else {
                throw CLIError(message: String(format: String(
                    localized: "cli.top.error.invalidWorkspace",
                    defaultValue: "top: invalid workspace handle '%@'"
                ), workspaceRaw))
            }
            params["workspace_id"] = workspaceHandle
        }
        if let caller = treeCallerContextFromEnvironment() {
            params["caller"] = caller
        }

        do {
            return try client.sendV2(method: "system.top", params: params, responseTimeout: responseTimeout)
        } catch let error as CLIError where error.message.hasPrefix("method_not_found:") {
            throw CLIError(message: String(localized: "cli.top.error.processDiagnosticsUnsupported", defaultValue: "cmux top requires a running cmux build that supports process diagnostics"))
        }
    }

    private func buildTreePayload(
        options: TreeCommandOptions,
        client: SocketClient
    ) throws -> [String: Any] {
        var params: [String: Any] = ["all_windows": options.includeAllWindows]
        let windowHandle = try normalizeWindowHandle(options.windowHandle, client: client)
        if options.includeAllWindows, windowHandle != nil {
            throw CLIError(message: "tree: --window cannot be combined with --all")
        }
        if let windowHandle {
            params["window_id"] = windowHandle
        }
        if let workspaceRaw = options.workspaceHandle {
            guard let workspaceHandle = try normalizeWorkspaceHandle(workspaceRaw, client: client, windowHandle: windowHandle) else {
                throw CLIError(message: "Invalid workspace handle")
            }
            params["workspace_id"] = workspaceHandle
        }
        if let caller = treeCallerContextFromEnvironment() {
            params["caller"] = caller
        }

        do {
            let payload = try client.sendV2(method: "system.tree", params: params)
            return treePayloadWithMarkers(payload)
        } catch let error as CLIError where error.message.hasPrefix("method_not_found:") {
            // Back-compat fallback for older servers that don't support system.tree.
            return try buildLegacyTreePayload(options: options, params: params, client: client)
        }
    }

    private func buildLegacyTreePayload(
        options: TreeCommandOptions,
        params: [String: Any],
        client: SocketClient
    ) throws -> [String: Any] {
        var identifyParams: [String: Any] = [:]
        let windowHandle = params["window_id"] as? String
        if let windowHandle {
            identifyParams["window_id"] = windowHandle
        }
        if let caller = params["caller"] as? [String: Any], !caller.isEmpty {
            identifyParams["caller"] = caller
        }

        let identifyPayload = try client.sendV2(method: "system.identify", params: identifyParams)
        let focused = identifyPayload["focused"] as? [String: Any] ?? [:]
        let caller = identifyPayload["caller"] as? [String: Any] ?? [:]
        let activePath = parseTreePath(payload: focused)
        let windows = try buildTreeWindowNodes(
            options: options,
            windowHandle: windowHandle,
            activePath: activePath,
            client: client
        )

        return treePayloadWithMarkers([
            "active": focused.isEmpty ? NSNull() : focused,
            "caller": caller.isEmpty ? NSNull() : caller,
            "windows": windows
        ])
    }

    private func buildTreeWindowNodes(
        options: TreeCommandOptions,
        windowHandle: String?,
        activePath: TreePath,
        client: SocketClient
    ) throws -> [[String: Any]] {
        let windowsPayload = try client.sendV2(method: "window.list")
        let allWindows = windowsPayload["windows"] as? [[String: Any]] ?? []

        if let workspaceRaw = options.workspaceHandle {
            guard let workspaceHandle = try normalizeWorkspaceHandle(workspaceRaw, client: client, windowHandle: windowHandle) else {
                throw CLIError(message: "Invalid workspace handle")
            }

            var workspaceParams: [String: Any] = ["workspace_id": workspaceHandle]
            if let windowHandle {
                workspaceParams["window_id"] = windowHandle
            }
            let workspaceListPayload = try client.sendV2(method: "workspace.list", params: workspaceParams)
            let workspaceWindowHandle = (workspaceListPayload["window_ref"] as? String) ?? (workspaceListPayload["window_id"] as? String)
            let explicitWindow = windowHandle.flatMap { handle in
                allWindows.first(where: { treeItemMatchesHandle($0, handle: handle) })
            }
            let window = explicitWindow
                ?? allWindows.first(where: { treeItemMatchesHandle($0, handle: workspaceWindowHandle) })
                ?? treeFallbackWindow(from: workspaceListPayload)

            let workspaces = workspaceListPayload["workspaces"] as? [[String: Any]] ?? []
            if workspaces.isEmpty {
                throw CLIError(message: "Workspace not found")
            }
            let workspaceNodes = try workspaces.map {
                try buildTreeWorkspaceNode(
                    workspace: $0,
                    activePath: activePath,
                    includeGlobalDock: true,
                    client: client
                )
            }
            var node = window
            let isActiveWindow = treeItemMatchesHandle(node, handle: activePath.windowHandle)
            node["current"] = isActiveWindow
            node["active"] = isActiveWindow
            node["workspaces"] = workspaceNodes
            node["workspace_count"] = workspaceNodes.count
            return [node]
        }

        let targetWindows: [[String: Any]]
        if options.includeAllWindows {
            targetWindows = allWindows
        } else if let windowHandle {
            targetWindows = allWindows.filter { treeItemMatchesHandle($0, handle: windowHandle) }
            if targetWindows.isEmpty {
                throw CLIError(message: "Window not found: \(windowHandle)")
            }
        } else if let currentWindowHandle = activePath.windowHandle {
            let currentOnly = allWindows.filter { treeItemMatchesHandle($0, handle: currentWindowHandle) }
            targetWindows = currentOnly.isEmpty ? Array(allWindows.prefix(1)) : currentOnly
        } else {
            targetWindows = Array(allWindows.prefix(1))
        }

        return try targetWindows.map {
            try buildTreeWindowNode(
                window: $0,
                activePath: activePath,
                client: client
            )
        }
    }

    private func treeFallbackWindow(from payload: [String: Any]) -> [String: Any] {
        let workspaces = payload["workspaces"] as? [[String: Any]] ?? []
        let selectedWorkspace = workspaces.first(where: { ($0["selected"] as? Bool) == true })
        return [
            "id": payload["window_id"] ?? NSNull(),
            "ref": payload["window_ref"] ?? NSNull(),
            "index": 0,
            "key": false,
            "visible": true,
            "workspace_count": workspaces.count,
            "selected_workspace_id": selectedWorkspace?["id"] ?? NSNull(),
            "selected_workspace_ref": selectedWorkspace?["ref"] ?? NSNull(),
        ]
    }

    private func buildTreeWindowNode(
        window: [String: Any],
        activePath: TreePath,
        client: SocketClient
    ) throws -> [String: Any] {
        var workspaceParams: [String: Any] = [:]
        if let windowHandle = treeItemHandle(window) {
            workspaceParams["window_id"] = windowHandle
        }
        let workspacePayload = try client.sendV2(method: "workspace.list", params: workspaceParams)
        let workspaces = workspacePayload["workspaces"] as? [[String: Any]] ?? []
        let workspaceNodes = try workspaces.map {
            try buildTreeWorkspaceNode(
                workspace: $0,
                activePath: activePath,
                includeGlobalDock: ($0["selected"] as? Bool) == true,
                client: client
            )
        }
        var windowNode = window
        let isActiveWindow = treeItemMatchesHandle(windowNode, handle: activePath.windowHandle)
        windowNode["current"] = isActiveWindow
        windowNode["active"] = isActiveWindow
        windowNode["workspaces"] = workspaceNodes
        windowNode["workspace_count"] = workspaceNodes.count
        return windowNode
    }

    private func buildTreeWorkspaceNode(
        workspace: [String: Any],
        activePath: TreePath,
        includeGlobalDock: Bool,
        client: SocketClient
    ) throws -> [String: Any] {
        var workspaceNode = workspace
        guard let workspaceHandle = treeItemHandle(workspace) else {
            workspaceNode["panes"] = []
            return workspaceNode
        }

        let panePayload = try client.sendV2(method: "pane.list", params: ["workspace_id": workspaceHandle])
        let surfacePayload = try client.sendV2(method: "surface.list", params: ["workspace_id": workspaceHandle])
        let panes = (panePayload["panes"] as? [[String: Any]] ?? []).filter {
            includeGlobalDock || ($0["dock_scope"] as? String) != "global"
        }
        let surfaces = (surfacePayload["surfaces"] as? [[String: Any]] ?? []).filter {
            includeGlobalDock || ($0["dock_scope"] as? String) != "global"
        }
        let browserURLsByHandle = fetchTreeBrowserURLs(
            workspaceHandle: workspaceHandle,
            surfaces: surfaces,
            client: client
        )

        var surfacesByPane: [String: [[String: Any]]] = [:]
        for surface in surfaces {
            var surfaceNode = surface
            if surfaceNode["selected"] == nil {
                surfaceNode["selected"] = (surfaceNode["selected_in_pane"] as? Bool) == true
            }
            surfaceNode["active"] = treeItemMatchesHandle(surfaceNode, handle: activePath.surfaceHandle)

            let surfaceType = ((surfaceNode["type"] as? String) ?? "").lowercased()
            if surfaceType == "browser",
               let url = treeBrowserURL(surface: surfaceNode, urlsByHandle: browserURLsByHandle),
               !url.isEmpty {
                surfaceNode["url"] = url
            } else {
                surfaceNode["url"] = NSNull()
            }

            guard let paneHandle = treeRelatedHandle(surfaceNode, refKey: "pane_ref", idKey: "pane_id") else {
                continue
            }
            surfacesByPane[paneHandle, default: []].append(surfaceNode)
        }

        for paneHandle in surfacesByPane.keys {
            surfacesByPane[paneHandle]?.sort {
                let lhs = intFromAny($0["index_in_pane"]) ?? intFromAny($0["index"]) ?? Int.max
                let rhs = intFromAny($1["index_in_pane"]) ?? intFromAny($1["index"]) ?? Int.max
                return lhs < rhs
            }
        }

        let paneNodes: [[String: Any]] = panes.map { pane in
            var paneNode = pane
            paneNode["active"] = treeItemMatchesHandle(paneNode, handle: activePath.paneHandle)
            if let paneHandle = treeItemHandle(paneNode) {
                paneNode["surfaces"] = surfacesByPane[paneHandle] ?? []
            } else {
                paneNode["surfaces"] = []
            }
            return paneNode
        }

        workspaceNode["active"] = treeItemMatchesHandle(workspaceNode, handle: activePath.workspaceHandle)
        workspaceNode["panes"] = paneNodes
        return workspaceNode
    }

    private func treeItemHandle(_ item: [String: Any]) -> String? {
        if let ref = item["ref"] as? String, !ref.isEmpty {
            return ref
        }
        if let id = item["id"] as? String, !id.isEmpty {
            return id
        }
        return nil
    }

    private func treeRelatedHandle(_ item: [String: Any], refKey: String, idKey: String) -> String? {
        if let ref = item[refKey] as? String, !ref.isEmpty {
            return ref
        }
        if let id = item[idKey] as? String, !id.isEmpty {
            return id
        }
        return nil
    }

    private func parseTreePath(payload: [String: Any]) -> TreePath {
        return TreePath(
            windowHandle: treeRelatedHandle(payload, refKey: "window_ref", idKey: "window_id"),
            workspaceHandle: treeRelatedHandle(payload, refKey: "workspace_ref", idKey: "workspace_id"),
            paneHandle: treeRelatedHandle(payload, refKey: "pane_ref", idKey: "pane_id"),
            surfaceHandle: treeRelatedHandle(payload, refKey: "surface_ref", idKey: "surface_id")
        )
    }

    func treeCallerContextFromEnvironment() -> [String: Any]? {
        let env = ProcessInfo.processInfo.environment
        let workspaceRaw = env["CMUX_WORKSPACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let surfaceRaw = env["CMUX_SURFACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        var caller: [String: Any] = [:]
        if let workspaceRaw, !workspaceRaw.isEmpty {
            caller["workspace_id"] = workspaceRaw
        }
        if let surfaceRaw, !surfaceRaw.isEmpty {
            caller["surface_id"] = surfaceRaw
        }
        return caller.isEmpty ? nil : caller
    }

    private func treePayloadWithMarkers(_ payload: [String: Any]) -> [String: Any] {
        let active = payload["active"] as? [String: Any] ?? [:]
        let caller = payload["caller"] as? [String: Any] ?? [:]
        let activePath = parseTreePath(payload: active)
        let callerPath = parseTreePath(payload: caller)
        var result = payload
        let windows = payload["windows"] as? [[String: Any]] ?? []
        result["windows"] = treeApplyMarkers(windows: windows, activePath: activePath, callerPath: callerPath)
        if result["active"] == nil {
            result["active"] = active.isEmpty ? NSNull() : active
        }
        if result["caller"] == nil {
            result["caller"] = caller.isEmpty ? NSNull() : caller
        }
        return result
    }

    private func treeApplyMarkers(
        windows: [[String: Any]],
        activePath: TreePath,
        callerPath: TreePath
    ) -> [[String: Any]] {
        return windows.map { window in
            var windowNode = window
            let isActiveWindow = treeItemMatchesHandle(windowNode, handle: activePath.windowHandle)
            windowNode["current"] = isActiveWindow
            windowNode["active"] = isActiveWindow

            let workspaces = window["workspaces"] as? [[String: Any]] ?? []
            let workspaceNodes = workspaces.map { workspace in
                var workspaceNode = workspace
                workspaceNode["active"] = treeItemMatchesHandle(workspaceNode, handle: activePath.workspaceHandle)

                let panes = workspace["panes"] as? [[String: Any]] ?? []
                let paneNodes = panes.map { pane in
                    var paneNode = pane
                    paneNode["active"] = treeItemMatchesHandle(paneNode, handle: activePath.paneHandle)

                    let surfaces = pane["surfaces"] as? [[String: Any]] ?? []
                    paneNode["surfaces"] = surfaces.map { surface in
                        var surfaceNode = surface
                        surfaceNode["active"] = treeItemMatchesHandle(surfaceNode, handle: activePath.surfaceHandle)
                        surfaceNode["here"] = treeItemMatchesHandle(surfaceNode, handle: callerPath.surfaceHandle)
                        return surfaceNode
                    }
                    return paneNode
                }

                workspaceNode["panes"] = paneNodes
                return workspaceNode
            }

            windowNode["workspaces"] = workspaceNodes
            return windowNode
        }
    }

    private func fetchTreeBrowserURLs(
        workspaceHandle: String,
        surfaces: [[String: Any]],
        client: SocketClient
    ) -> [String: String] {
        let hasBrowserSurfaces = surfaces.contains {
            (($0["type"] as? String) ?? "").lowercased() == "browser"
        }
        guard hasBrowserSurfaces else { return [:] }

        if let payload = try? client.sendV2(
            method: "browser.tab.list",
            params: ["workspace_id": workspaceHandle]
        ) {
            let tabs = payload["tabs"] as? [[String: Any]] ?? []
            var urlByHandle: [String: String] = [:]
            for tab in tabs {
                guard let url = tab["url"] as? String, !url.isEmpty else { continue }
                if let id = tab["id"] as? String, !id.isEmpty {
                    urlByHandle[id] = url
                }
                if let ref = tab["ref"] as? String, !ref.isEmpty {
                    urlByHandle[ref] = url
                }
            }
            return urlByHandle
        }

        // Fallback for older servers that may not support browser.tab.list.
        var fallbackURLs: [String: String] = [:]
        for surface in surfaces {
            guard ((surface["type"] as? String) ?? "").lowercased() == "browser" else { continue }
            guard let surfaceHandle = treeItemHandle(surface) else { continue }
            guard let payload = try? client.sendV2(
                method: "browser.url.get",
                params: ["workspace_id": workspaceHandle, "surface_id": surfaceHandle]
            ),
            let url = payload["url"] as? String,
            !url.isEmpty else {
                continue
            }
            fallbackURLs[surfaceHandle] = url
            if let id = surface["id"] as? String, !id.isEmpty {
                fallbackURLs[id] = url
            }
            if let ref = surface["ref"] as? String, !ref.isEmpty {
                fallbackURLs[ref] = url
            }
        }
        return fallbackURLs
    }

    private func treeBrowserURL(surface: [String: Any], urlsByHandle: [String: String]) -> String? {
        if let id = surface["id"] as? String, let url = urlsByHandle[id] {
            return url
        }
        if let ref = surface["ref"] as? String, let url = urlsByHandle[ref] {
            return url
        }
        if let handle = treeItemHandle(surface), let url = urlsByHandle[handle] {
            return url
        }
        return nil
    }

    private func treeItemMatchesHandle(_ item: [String: Any], handle: String?) -> Bool {
        guard let handle = handle?.trimmingCharacters(in: .whitespacesAndNewlines), !handle.isEmpty else {
            return false
        }
        return (item["id"] as? String) == handle || (item["ref"] as? String) == handle
    }

    private func renderTreeText(windows: [[String: Any]], idFormat: CLIIDFormat) -> String {
        guard !windows.isEmpty else { return "No windows" }

        var lines: [String] = []
        for window in windows {
            lines.append(treeWindowLabel(window, idFormat: idFormat))

            let workspaces = window["workspaces"] as? [[String: Any]] ?? []
            for (workspaceIndex, workspace) in workspaces.enumerated() {
                let workspaceIsLast = workspaceIndex == workspaces.count - 1
                let workspaceBranch = workspaceIsLast ? "└── " : "├── "
                let workspaceIndent = workspaceIsLast ? "    " : "│   "
                lines.append("\(workspaceBranch)\(treeWorkspaceLabel(workspace, idFormat: idFormat))")

                let panes = workspace["panes"] as? [[String: Any]] ?? []
                for (paneIndex, pane) in panes.enumerated() {
                    let paneIsLast = paneIndex == panes.count - 1
                    let paneBranch = paneIsLast ? "└── " : "├── "
                    let paneIndent = paneIsLast ? "    " : "│   "
                    lines.append("\(workspaceIndent)\(paneBranch)\(treePaneLabel(pane, idFormat: idFormat))")

                    let surfaces = pane["surfaces"] as? [[String: Any]] ?? []
                    for (surfaceIndex, surface) in surfaces.enumerated() {
                        let surfaceIsLast = surfaceIndex == surfaces.count - 1
                        let surfaceBranch = surfaceIsLast ? "└── " : "├── "
                        lines.append("\(workspaceIndent)\(paneIndent)\(surfaceBranch)\(treeSurfaceLabel(surface, idFormat: idFormat))")
                    }
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    private func treeWindowLabel(_ window: [String: Any], idFormat: CLIIDFormat) -> String {
        var parts = ["window \(textHandle(window, idFormat: idFormat))"]
        if (window["current"] as? Bool) == true {
            parts.append("[current]")
        }
        if (window["active"] as? Bool) == true {
            parts.append("◀ active")
        }
        return parts.joined(separator: " ")
    }

    private func treeWorkspaceLabel(_ workspace: [String: Any], idFormat: CLIIDFormat) -> String {
        var parts = ["workspace \(textHandle(workspace, idFormat: idFormat))"]
        let title = (workspace["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty {
            parts.append("\"\(title)\"")
        }
        if (workspace["selected"] as? Bool) == true {
            parts.append("[selected]")
        }
        if (workspace["active"] as? Bool) == true {
            parts.append("◀ active")
        }
        return parts.joined(separator: " ")
    }

    private func treePaneLabel(_ pane: [String: Any], idFormat: CLIIDFormat) -> String {
        var parts = ["pane \(textHandle(pane, idFormat: idFormat))"]
        if let dockScope = pane["dock_scope"] as? String {
            parts.append("[dock:\(dockScope)]")
        }
        if (pane["focused"] as? Bool) == true {
            parts.append("[focused]")
        }
        if (pane["active"] as? Bool) == true {
            parts.append("◀ active")
        }
        return parts.joined(separator: " ")
    }

    private func treeSurfaceLabel(_ surface: [String: Any], idFormat: CLIIDFormat) -> String {
        let rawType = ((surface["type"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let surfaceType = rawType.isEmpty ? "unknown" : rawType
        var parts = ["surface \(textHandle(surface, idFormat: idFormat))", "[\(surfaceType)]"]
        if let dockScope = surface["dock_scope"] as? String {
            parts.append("[dock:\(dockScope)]")
        }
        let title = (surface["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty {
            parts.append("\"\(title)\"")
        }
        if (surface["selected"] as? Bool) == true {
            parts.append("[selected]")
        }
        if (surface["active"] as? Bool) == true {
            parts.append("◀ active")
        }
        if (surface["here"] as? Bool) == true {
            parts.append("◀ here")
        }
        if let tty = surface["tty"] as? String, !tty.isEmpty {
            parts.append("tty=\(tty)")
        }
        if let health = surface["render_health"] as? String,
           health == "awaiting_frame" || health == "not_rendering" || health == "shell_exited" { parts.append("[\(health)]") }
        if surfaceType.lowercased() == "browser",
           let url = surface["url"] as? String,
           !url.isEmpty {
            parts.append(url)
        }
        return parts.joined(separator: " ")
    }

    private func dockScopeTag(_ item: [String: Any]) -> String {
        guard let scope = item["dock_scope"] as? String else { return "" }
        return "  [dock:\(scope)]"
    }

    private func renderTopText(
        payload: [String: Any],
        idFormat: CLIIDFormat,
        showProcesses: Bool,
        sortKey: TopSortKey? = nil
    ) -> String {
        let windows = payload["windows"] as? [[String: Any]] ?? []
        guard !windows.isEmpty else { return "No windows" }

        var lines: [String] = ["  CPU%    MEMORY  PROC  NODE"]
        if let totals = payload["totals"] as? [String: Any] {
            lines.append("\(topResourceColumns(resources: totals))total")
        }

        for window in topSortedItems(windows, sortKey: sortKey, node: { $0 }) {
            lines.append("\(topResourceColumns(node: window))\(topWindowLabel(window, idFormat: idFormat))")

            let windowProcesses = showProcesses ? (window["processes"] as? [[String: Any]] ?? []) : []
            let workspaces = window["workspaces"] as? [[String: Any]] ?? []
            let windowChildren = topSortedItems(
                windowProcesses.map { TopWindowChild.process($0) } + workspaces.map { TopWindowChild.workspace($0) },
                sortKey: sortKey,
                node: { $0.node }
            )
            for (windowChildIndex, windowChild) in windowChildren.enumerated() {
                let windowChildIsLast = windowChildIndex == windowChildren.count - 1
                let windowChildBranch = windowChildIsLast ? "└── " : "├── "
                let windowChildIndent = windowChildIsLast ? "    " : "│   "

                switch windowChild {
                case .process(let process):
                    lines.append("\(topResourceColumns(node: process))\(windowChildBranch)\(topProcessLabel(process))")
                    appendTopProcessLines(
                        process["children"] as? [[String: Any]] ?? [],
                        to: &lines,
                        indent: windowChildIndent,
                        sortKey: sortKey
                    )
                case .workspace(let workspace):
                    lines.append("\(topResourceColumns(node: workspace))\(windowChildBranch)\(topWorkspaceLabel(workspace, idFormat: idFormat))")

                    let tags = workspace["tags"] as? [[String: Any]] ?? []
                    let panes = workspace["panes"] as? [[String: Any]] ?? []
                    let workspaceChildren = topSortedItems(
                        tags.map { TopWorkspaceChild.tag($0) } + panes.map { TopWorkspaceChild.pane($0) },
                        sortKey: sortKey,
                        node: { $0.node }
                    )

                    for (workspaceChildIndex, workspaceChild) in workspaceChildren.enumerated() {
                        let childIsLast = workspaceChildIndex == workspaceChildren.count - 1
                        switch workspaceChild {
                        case .tag(let tag):
                            let tagIsLast = childIsLast
                            let tagBranch = tagIsLast ? "└── " : "├── "
                            let tagIndent = tagIsLast ? "    " : "│   "
                            lines.append("\(topResourceColumns(node: tag))\(windowChildIndent)\(tagBranch)\(topTagLabel(tag))")
                            if showProcesses {
                                appendTopProcessLines(
                                    tag["processes"] as? [[String: Any]] ?? [],
                                    to: &lines,
                                    indent: windowChildIndent + tagIndent,
                                    sortKey: sortKey
                                )
                            }
                        case .pane(let pane):
                            let paneIsLast = childIsLast
                            let paneBranch = paneIsLast ? "└── " : "├── "
                            let paneIndent = paneIsLast ? "    " : "│   "
                            lines.append("\(topResourceColumns(node: pane))\(windowChildIndent)\(paneBranch)\(topPaneLabel(pane, idFormat: idFormat))")

                            let surfaces = topSortedItems(pane["surfaces"] as? [[String: Any]] ?? [], sortKey: sortKey, node: { $0 })
                            for (surfaceIndex, surface) in surfaces.enumerated() {
                                let surfaceIsLast = surfaceIndex == surfaces.count - 1
                                let surfaceBranch = surfaceIsLast ? "└── " : "├── "
                                let surfaceIndent = surfaceIsLast ? "    " : "│   "
                                lines.append("\(topResourceColumns(node: surface))\(windowChildIndent)\(paneIndent)\(surfaceBranch)\(topSurfaceLabel(surface, idFormat: idFormat))")

                                let webviews = surface["webviews"] as? [[String: Any]] ?? []
                                let surfaceProcesses = showProcesses ? (surface["processes"] as? [[String: Any]] ?? []) : []
                                let surfaceChildren = topSortedItems(
                                    webviews.map { TopSurfaceChild.webview($0) } + surfaceProcesses.map { TopSurfaceChild.process($0) },
                                    sortKey: sortKey,
                                    node: { $0.node }
                                )
                                for (surfaceChildIndex, surfaceChild) in surfaceChildren.enumerated() {
                                    let surfaceChildIsLast = surfaceChildIndex == surfaceChildren.count - 1
                                    let surfaceChildBranch = surfaceChildIsLast ? "└── " : "├── "
                                    let surfaceChildIndent = surfaceChildIsLast ? "    " : "│   "

                                    switch surfaceChild {
                                    case .webview(let webview):
                                        lines.append("\(topResourceColumns(node: webview))\(windowChildIndent)\(paneIndent)\(surfaceIndent)\(surfaceChildBranch)\(topWebViewLabel(webview))")
                                        if showProcesses {
                                            appendTopProcessLines(
                                                webview["processes"] as? [[String: Any]] ?? [],
                                                to: &lines,
                                                indent: windowChildIndent + paneIndent + surfaceIndent + surfaceChildIndent,
                                                sortKey: sortKey
                                            )
                                        }
                                    case .process(let process):
                                        appendTopProcessLine(
                                            process,
                                            to: &lines,
                                            indent: windowChildIndent + paneIndent + surfaceIndent,
                                            branch: surfaceChildBranch,
                                            childIndent: surfaceChildIndent,
                                            sortKey: sortKey
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    private enum TopWindowChild {
        case process([String: Any])
        case workspace([String: Any])

        var node: [String: Any] {
            switch self {
            case .process(let node), .workspace(let node):
                return node
            }
        }
    }

    private enum TopWorkspaceChild {
        case tag([String: Any])
        case pane([String: Any])

        var node: [String: Any] {
            switch self {
            case .tag(let node), .pane(let node):
                return node
            }
        }
    }

    private enum TopSurfaceChild {
        case webview([String: Any])
        case process([String: Any])

        var node: [String: Any] {
            switch self {
            case .webview(let node), .process(let node):
                return node
            }
        }
    }

    private func topSortedItems<T>(
        _ items: [T],
        sortKey: TopSortKey?,
        node: (T) -> [String: Any]
    ) -> [T] {
        guard let sortKey else { return items }
        return items.enumerated().sorted { lhs, rhs in
            let lhsValue = topSortValue(node(lhs.element), sortKey: sortKey)
            let rhsValue = topSortValue(node(rhs.element), sortKey: sortKey)
            guard lhsValue != rhsValue else { return lhs.offset < rhs.offset }
            return lhsValue > rhsValue
        }.map(\.element)
    }

    private func topSortValue(_ node: [String: Any], sortKey: TopSortKey) -> Double {
        let resources = node["resources"] as? [String: Any] ?? [:]
        switch sortKey {
        case .cpu:
            let value = topDouble(resources["cpu_percent"])
            return value.isFinite ? value : 0
        case .memory:
            return Double(topMemoryBytes(resources))
        case .proc:
            return Double(topInt(resources["process_count"]) ?? 0)
        }
    }

    private struct TopFlatRow {
        let resources: [String: Any]
        let kind: String
        let ref: String
        let parentRef: String
        let title: String
        let ordinal: Int
    }

    private func renderTopFlatTSV(
        payload: [String: Any],
        idFormat: CLIIDFormat,
        showProcesses: Bool,
        sortKey: TopSortKey? = nil
    ) -> String {
        let windows = payload["windows"] as? [[String: Any]] ?? []
        guard !windows.isEmpty else { return "" }

        var rows: [TopFlatRow] = []
        var ordinal = 0
        if let totals = payload["totals"] as? [String: Any] {
            appendTopFlatRow(
                resources: totals,
                kind: "total",
                ref: "total",
                parentRef: "",
                title: "",
                ordinal: &ordinal,
                to: &rows
            )
        }

        for window in topSortedItems(windows, sortKey: sortKey, node: { $0 }) {
            let windowRef = topFlatHandle(window, fallback: "window", idFormat: idFormat)
            appendTopFlatNode(
                window,
                kind: "window",
                ref: windowRef,
                parentRef: "total",
                title: "",
                ordinal: &ordinal,
                to: &rows
            )

            let windowProcesses = showProcesses ? (window["processes"] as? [[String: Any]] ?? []) : []
            let workspaces = window["workspaces"] as? [[String: Any]] ?? []
            let windowChildren = topSortedItems(
                windowProcesses.map { TopWindowChild.process($0) } + workspaces.map { TopWindowChild.workspace($0) },
                sortKey: sortKey,
                node: { $0.node }
            )
            for windowChild in windowChildren {
                switch windowChild {
                case .process(let process):
                    appendTopFlatProcesses(
                        [process],
                        parentRef: windowRef,
                        ordinal: &ordinal,
                        to: &rows,
                        sortKey: sortKey
                    )
                case .workspace(let workspace):
                    let workspaceRef = topFlatHandle(workspace, fallback: "workspace", idFormat: idFormat)
                    appendTopFlatNode(
                        workspace,
                        kind: "workspace",
                        ref: workspaceRef,
                        parentRef: windowRef,
                        title: workspace["title"] as? String ?? "",
                        ordinal: &ordinal,
                        to: &rows
                    )

                    let tags = workspace["tags"] as? [[String: Any]] ?? []
                    let panes = workspace["panes"] as? [[String: Any]] ?? []
                    let workspaceChildren = topSortedItems(
                        tags.map { TopWorkspaceChild.tag($0) } + panes.map { TopWorkspaceChild.pane($0) },
                        sortKey: sortKey,
                        node: { $0.node }
                    )
                    for workspaceChild in workspaceChildren {
                        switch workspaceChild {
                        case .tag(let tag):
                            let tagRef = topFlatHandle(tag, fallback: topLabelText(tag["key"] as? String), idFormat: idFormat)
                            appendTopFlatNode(
                                tag,
                                kind: "tag",
                                ref: tagRef,
                                parentRef: workspaceRef,
                                title: tag["value"] as? String ?? "",
                                ordinal: &ordinal,
                                to: &rows
                            )
                            if showProcesses {
                                appendTopFlatProcesses(
                                    tag["processes"] as? [[String: Any]] ?? [],
                                    parentRef: tagRef,
                                    ordinal: &ordinal,
                                    to: &rows,
                                    sortKey: sortKey
                                )
                            }
                        case .pane(let pane):
                            let paneRef = topFlatHandle(pane, fallback: "pane", idFormat: idFormat)
                            appendTopFlatNode(
                                pane,
                                kind: "pane",
                                ref: paneRef,
                                parentRef: workspaceRef,
                                title: "",
                                ordinal: &ordinal,
                                to: &rows
                            )

                            let surfaces = topSortedItems(pane["surfaces"] as? [[String: Any]] ?? [], sortKey: sortKey, node: { $0 })
                            for surface in surfaces {
                                let surfaceRef = topFlatHandle(surface, fallback: "surface", idFormat: idFormat)
                                appendTopFlatNode(
                                    surface,
                                    kind: "surface",
                                    ref: surfaceRef,
                                    parentRef: paneRef,
                                    title: surface["title"] as? String ?? "",
                                    ordinal: &ordinal,
                                    to: &rows
                                )

                                let webviews = surface["webviews"] as? [[String: Any]] ?? []
                                let surfaceProcesses = showProcesses ? (surface["processes"] as? [[String: Any]] ?? []) : []
                                let surfaceChildren = topSortedItems(
                                    webviews.map { TopSurfaceChild.webview($0) } + surfaceProcesses.map { TopSurfaceChild.process($0) },
                                    sortKey: sortKey,
                                    node: { $0.node }
                                )
                                for surfaceChild in surfaceChildren {
                                    switch surfaceChild {
                                    case .webview(let webview):
                                        let fallback = topInt(webview["pid"]).map { "pid:\($0)" } ?? "webview"
                                        let webviewRef = topFlatHandle(webview, fallback: fallback, idFormat: idFormat)
                                        appendTopFlatNode(
                                            webview,
                                            kind: "webview",
                                            ref: webviewRef,
                                            parentRef: surfaceRef,
                                            title: webview["title"] as? String ?? "",
                                            ordinal: &ordinal,
                                            to: &rows
                                        )
                                        if showProcesses {
                                            appendTopFlatProcesses(
                                                webview["processes"] as? [[String: Any]] ?? [],
                                                parentRef: webviewRef,
                                                ordinal: &ordinal,
                                                to: &rows,
                                                sortKey: sortKey
                                            )
                                        }
                                    case .process(let process):
                                        appendTopFlatProcesses(
                                            [process],
                                            parentRef: surfaceRef,
                                            ordinal: &ordinal,
                                            to: &rows,
                                            sortKey: sortKey
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return rows.map(topFlatTSVLine).joined(separator: "\n")
    }

    private func appendTopFlatNode(
        _ node: [String: Any],
        kind: String,
        ref: String,
        parentRef: String,
        title: String,
        ordinal: inout Int,
        to rows: inout [TopFlatRow]
    ) {
        appendTopFlatRow(
            resources: node["resources"] as? [String: Any] ?? [:],
            kind: kind,
            ref: ref,
            parentRef: parentRef,
            title: title,
            ordinal: &ordinal,
            to: &rows
        )
    }

    private func appendTopFlatProcesses(
        _ processes: [[String: Any]],
        parentRef: String,
        ordinal: inout Int,
        to rows: inout [TopFlatRow],
        sortKey: TopSortKey?
    ) {
        for process in topSortedItems(processes, sortKey: sortKey, node: { $0 }) {
            let processRef = topInt(process["pid"]).map(String.init)
                ?? topFlatHandle(process, fallback: "process", idFormat: .refs)
            appendTopFlatNode(
                process,
                kind: "process",
                ref: processRef,
                parentRef: parentRef,
                title: process["name"] as? String ?? "",
                ordinal: &ordinal,
                to: &rows
            )
            appendTopFlatProcesses(
                process["children"] as? [[String: Any]] ?? [],
                parentRef: processRef,
                ordinal: &ordinal,
                to: &rows,
                sortKey: sortKey
            )
        }
    }

    private func appendTopFlatRow(
        resources: [String: Any],
        kind: String,
        ref: String,
        parentRef: String,
        title: String,
        ordinal: inout Int,
        to rows: inout [TopFlatRow]
    ) {
        rows.append(TopFlatRow(
            resources: resources,
            kind: kind,
            ref: ref,
            parentRef: parentRef,
            title: title,
            ordinal: ordinal
        ))
        ordinal += 1
    }

    private func topFlatHandle(_ node: [String: Any], fallback: String, idFormat: CLIIDFormat) -> String {
        let handle = topLabelText(textHandle(node, idFormat: idFormat))
        if handle != "?" {
            return handle
        }
        let sanitizedFallback = topLabelText(fallback)
        return sanitizedFallback.isEmpty ? "unknown" : sanitizedFallback
    }

    private func topFlatTSVLine(_ row: TopFlatRow) -> String {
        [
            topFlatCPU(row.resources),
            String(topMemoryBytes(row.resources)),
            String(topInt(row.resources["process_count"]) ?? 0),
            topTSVField(row.kind),
            topTSVField(row.ref),
            topTSVField(row.parentRef),
            topTSVField(row.title),
        ].joined(separator: "\t")
    }

    private func topFlatCPU(_ resources: [String: Any]) -> String {
        let value = topDouble(resources["cpu_percent"])
        guard value.isFinite else { return "0.0" }
        return String(format: "%.1f", value)
    }

    private func topTSVField(_ raw: String) -> String {
        topLabelText(raw)
    }

    private func appendTopProcessLines(
        _ processes: [[String: Any]],
        to lines: inout [String],
        indent: String,
        sortKey: TopSortKey?
    ) {
        let sortedProcesses = topSortedItems(processes, sortKey: sortKey, node: { $0 })
        for (index, process) in sortedProcesses.enumerated() {
            let isLast = index == sortedProcesses.count - 1
            let branch = isLast ? "└── " : "├── "
            let childIndent = isLast ? "    " : "│   "
            appendTopProcessLine(
                process,
                to: &lines,
                indent: indent,
                branch: branch,
                childIndent: childIndent,
                sortKey: sortKey
            )
        }
    }

    private func appendTopProcessLine(
        _ process: [String: Any],
        to lines: inout [String],
        indent: String,
        branch: String,
        childIndent: String,
        sortKey: TopSortKey?
    ) {
        lines.append("\(topResourceColumns(node: process))\(indent)\(branch)\(topProcessLabel(process))")
        appendTopProcessLines(
            process["children"] as? [[String: Any]] ?? [],
            to: &lines,
            indent: indent + childIndent,
            sortKey: sortKey
        )
    }

    private func topWindowLabel(_ window: [String: Any], idFormat: CLIIDFormat) -> String {
        var parts = ["window \(textHandle(window, idFormat: idFormat))"]
        if (window["key"] as? Bool) == true {
            parts.append("[key]")
        }
        if (window["visible"] as? Bool) == false {
            parts.append("[hidden]")
        }
        return parts.joined(separator: " ")
    }

    private func topWorkspaceLabel(_ workspace: [String: Any], idFormat: CLIIDFormat) -> String {
        var parts = ["workspace \(textHandle(workspace, idFormat: idFormat))"]
        let title = topLabelText(workspace["title"] as? String)
        if !title.isEmpty {
            parts.append("\"\(title)\"")
        }
        if (workspace["selected"] as? Bool) == true {
            parts.append("[selected]")
        }
        if (workspace["pinned"] as? Bool) == true {
            parts.append("[pinned]")
        }
        return parts.joined(separator: " ")
    }

    private func topPaneLabel(_ pane: [String: Any], idFormat: CLIIDFormat) -> String {
        var parts = ["pane \(textHandle(pane, idFormat: idFormat))"]
        if (pane["focused"] as? Bool) == true {
            parts.append("[focused]")
        }
        return parts.joined(separator: " ")
    }

    private func topSurfaceLabel(_ surface: [String: Any], idFormat: CLIIDFormat) -> String {
        let rawType = topLabelText(surface["type"] as? String)
        let surfaceType = rawType.isEmpty ? "unknown" : rawType
        var parts = ["surface \(textHandle(surface, idFormat: idFormat))", "[\(surfaceType)]"]
        let title = topLabelText(surface["title"] as? String)
        if !title.isEmpty {
            parts.append("\"\(title)\"")
        }
        if (surface["selected"] as? Bool) == true {
            parts.append("[selected]")
        }
        let tty = topLabelText(surface["tty"] as? String)
        if !tty.isEmpty {
            parts.append("tty=\(tty)")
        }
        if let pid = topInt(surface["browser_web_content_pid"]) {
            parts.append("webpid=\(pid)")
        }
        let url = topLabelText(surface["url"] as? String)
        if surfaceType.lowercased() == "browser", !url.isEmpty {
            parts.append(url)
        }
        return parts.joined(separator: " ")
    }

    private func topTagLabel(_ tag: [String: Any]) -> String {
        let key = topLabelText(tag["key"] as? String)
        let value = topLabelText(tag["value"] as? String)
        var parts = ["tag \(key.isEmpty ? "unknown" : key)"]
        if !value.isEmpty {
            parts.append("\"\(value)\"")
        }
        if (tag["visible"] as? Bool) == false {
            parts.append("[pid-only]")
        }
        if let pid = topInt(tag["pid"]) {
            parts.append("pid=\(pid)")
        }
        return parts.joined(separator: " ")
    }

    private func topWebViewLabel(_ webview: [String: Any]) -> String {
        var parts = ["webview"]
        if let pid = topInt(webview["pid"]) {
            parts.append("pid=\(pid)")
        } else {
            parts.append("pid=unknown")
        }
        if let sharedCount = topInt(webview["shared_process_count"]), sharedCount > 1 {
            parts.append("[shared x\(sharedCount)]")
        }
        let title = topLabelText(webview["title"] as? String)
        if !title.isEmpty {
            parts.append("\"\(title)\"")
        }
        let url = topLabelText(webview["url"] as? String)
        if !url.isEmpty {
            parts.append(url)
        }
        return parts.joined(separator: " ")
    }

    private func topProcessLabel(_ process: [String: Any]) -> String {
        let pid = topInt(process["pid"]).map(String.init) ?? "?"
        let name = topLabelText(process["name"] as? String)
        let label = name.isEmpty ? "process" : name
        var parts = ["process", pid, label]
        let attributionReason = topLabelText(process["attribution_reason"] as? String)
        if !attributionReason.isEmpty {
            parts.append("[\(attributionReason)]")
        }
        return parts.joined(separator: " ")
    }

    private func topResourceColumns(node: [String: Any]) -> String {
        topResourceColumns(resources: node["resources"] as? [String: Any] ?? [:])
    }

    private func topResourceColumns(resources: [String: Any]) -> String {
        let cpu = topDouble(resources["cpu_percent"])
        let memory = topMemoryBytes(resources)
        let count = topInt(resources["process_count"]) ?? 0
        let cpuText = String(format: "%6.1f%%", cpu)
        let memoryText = padLeft(formatBytes(memory), width: 9)
        let countText = padLeft(String(count), width: 5)
        return "\(cpuText) \(memoryText) \(countText)  "
    }

    private func topMemoryBytes(_ resources: [String: Any]) -> Int64 {
        if resources["memory_bytes"] != nil {
            return topInt64(resources["memory_bytes"])
        }
        return topInt64(resources["resident_bytes"])
    }

    func formatBytes(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(max(0, bytes))
        var unitIndex = 0
        while value >= 1024, unitIndex < units.count - 1 {
            value /= 1024
            unitIndex += 1
        }
        if unitIndex == 0 {
            return "\(Int(value)) \(units[unitIndex])"
        }
        return String(format: "%.1f %@", value, units[unitIndex])
    }

    func padLeft(_ value: String, width: Int) -> String {
        guard value.count < width else { return value }
        return String(repeating: " ", count: width - value.count) + value
    }

    func topInt(_ raw: Any?) -> Int? {
        if let value = raw as? Int {
            return value
        }
        if let value = raw as? NSNumber {
            return value.intValue
        }
        if let value = raw as? String {
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    func topInt64(_ raw: Any?) -> Int64 {
        if let value = raw as? Int64 {
            return value
        }
        if let value = raw as? Int {
            return Int64(value)
        }
        if let value = raw as? NSNumber {
            return value.int64Value
        }
        if let value = raw as? String,
           let parsed = Int64(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }
        return 0
    }

    private func topDouble(_ raw: Any?) -> Double {
        if let value = raw as? Double {
            return value
        }
        if let value = raw as? NSNumber {
            return value.doubleValue
        }
        if let value = raw as? String,
           let parsed = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }
        return 0
    }

    func isUUID(_ value: String) -> Bool {
        return UUID(uuidString: value) != nil
    }

    private func parseRPCParams(_ args: [String]) throws -> [String: Any] {
        guard !args.isEmpty else { return [:] }
        let rawArgument: String
        if args == ["-"] {
            // Params can carry secrets, such as an SSH foreground-auth token,
            // that must not appear in the process arguments.
            rawArgument = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        } else {
            rawArgument = args.joined(separator: " ")
        }
        let raw = rawArgument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [:] }
        guard let data = raw.data(using: .utf8) else {
            throw CLIError(message: "rpc params must be valid UTF-8 JSON")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw CLIError(message: "rpc params must be valid JSON: \(error.localizedDescription)")
        }
        guard let params = object as? [String: Any] else {
            throw CLIError(message: "rpc params must be a JSON object")
        }
        return params
    }

    struct CallerTerminalBinding {
        let workspaceId: String
        let surfaceId: String
    }

    func resolveTerminalBinding(ttyName: String, client: SocketClient) -> CallerTerminalBinding? {
        guard let payload = try? client.sendV2(method: "debug.terminals") else {
            return nil
        }
        let terminals = payload["terminals"] as? [[String: Any]] ?? []
        for terminal in terminals {
            guard normalizedTTYName(terminal["tty"] as? String) == ttyName,
                  let workspaceId = normalizedHandleValue(terminal["workspace_id"] as? String),
                  let surfaceId = normalizedHandleValue(terminal["surface_id"] as? String) else {
                continue
            }
            return CallerTerminalBinding(workspaceId: workspaceId, surfaceId: surfaceId)
        }
        return nil
    }

    func resolveCallerTTYName(includeAmbientTTY: Bool = true) -> String? {
        let env = ProcessInfo.processInfo.environment
        for key in includeAmbientTTY ? ["CMUX_CLI_TTY_NAME", "CMUX_TTY_NAME", "TTY", "SSH_TTY"] : ["CMUX_CLI_TTY_NAME", "CMUX_TTY_NAME"] {
            if let ttyName = normalizedTTYName(env[key]) {
                return ttyName
            }
        }
        return resolveCallerDescriptorTTYName()
    }

    func implicitCallerIdentifyResponse(
        client: SocketClient,
        processEnvironment: [String: String]
    ) throws -> [String: Any] {
        let callerTTY = resolveCallerDescriptorTTYName()
            ?? resolveCallerTTYName(includeAmbientTTY: false)
        if let callerTTY {
            let ttyResponse = try client.sendV2(
                method: "system.identify",
                params: ["caller_tty": callerTTY]
            )
            if identifiedCallerSurfaceID(in: ttyResponse) != nil
                || identifyResponseHasMalformedCallerSurface(ttyResponse) {
                return ttyResponse
            }
            if let environmentParams = try implicitCallerEnvironmentIdentifyParams(
                client: client,
                processEnvironment: processEnvironment
            ) {
                return try client.sendV2(
                    method: "system.identify",
                    params: environmentParams
                )
            }
            return ttyResponse
        }

        if let environmentParams = try implicitCallerEnvironmentIdentifyParams(
            client: client,
            processEnvironment: processEnvironment
        ) {
            return try client.sendV2(
                method: "system.identify",
                params: environmentParams
            )
        }
        return try client.sendV2(method: "system.identify")
    }

    func identifiedCallerSurfaceID(in response: [String: Any]) -> String? {
        guard let caller = response["caller"] as? [String: Any],
              let surfaceID = normalizedHandleValue(caller["surface_id"] as? String),
              isUUID(surfaceID) else {
            return nil
        }
        return surfaceID
    }

    private func implicitCallerEnvironmentIdentifyParams(
        client: SocketClient,
        processEnvironment: [String: String]
    ) throws -> [String: Any]? {
        let workspaceArg = normalizedHandleValue(processEnvironment["CMUX_WORKSPACE_ID"])
        let surfaceArg = normalizedHandleValue(processEnvironment["CMUX_SURFACE_ID"])
        guard workspaceArg != nil || surfaceArg != nil else { return nil }

        let workspaceID = try normalizeWorkspaceHandle(
            workspaceArg,
            client: client,
            allowCurrent: surfaceArg != nil
        )
        var caller: [String: Any] = [:]
        if let workspaceID {
            caller["workspace_id"] = workspaceID
        }
        if let surfaceArg {
            guard let surfaceID = try normalizeSurfaceHandle(
                surfaceArg,
                client: client,
                workspaceHandle: workspaceID,
                windowHandle: nil
            ) else {
                return nil
            }
            caller["surface_id"] = surfaceID
        }
        guard !caller.isEmpty else { return nil }
        return ["caller": caller]
    }

    private func identifyResponseHasMalformedCallerSurface(
        _ response: [String: Any]
    ) -> Bool {
        guard let caller = response["caller"] as? [String: Any],
              let surface = caller["surface_id"],
              !(surface is NSNull) else {
            return false
        }
        return identifiedCallerSurfaceID(in: response) == nil
    }

    func resolveCallerDescriptorTTYName() -> String? {
        for fileDescriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            if let rawTTYName = ttyname(fileDescriptor),
               let ttyName = normalizedTTYName(String(cString: rawTTYName)) {
                return ttyName
            }
        }
        return nil
    }

    func normalizedTTYName(_ raw: String?) -> String? {
        guard let trimmed = normalizedHandleValue(raw == "not a tty" ? nil : raw) else {
            return nil
        }
        let components = trimmed.split(separator: "/")
        if let last = components.last, !last.isEmpty {
            return String(last)
        }
        return trimmed
    }

    func normalizedHandleValue(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    // MARK: - Feed history

    private struct FeedTUIOption {
        let id: String
        let label: String
    }

    private struct FeedTUIQuestion {
        let id: String
        let prompt: String
        let multiSelect: Bool
        let options: [FeedTUIOption]
    }

    private struct FeedTUIItem {
        let id: String
        let requestId: String?
        let workstreamId: String
        let source: String
        let kind: String
        let status: String
        let createdAt: Date?
        let title: String
        let detail: String
        let toolInputJSON: String
        let toolInputCapabilitiesJSON: String
        let defaultMode: String?
        let questionMultiSelect: Bool
        let questionOptions: [FeedTUIOption]
        let questions: [FeedTUIQuestion]

        var isPending: Bool {
            status == "pending"
        }

        var canResolve: Bool {
            isPending && requestId != nil &&
                (kind == "permissionRequest" || kind == "exitPlan" || kind == "question")
        }

        static func parse(_ dict: [String: Any]) -> FeedTUIItem? {
            guard let id = dict["id"] as? String,
                  let workstreamId = dict["workstream_id"] as? String,
                  let source = dict["source"] as? String,
                  let kind = dict["kind"] as? String,
                  let status = dict["status"] as? String else {
                return nil
            }
            let title = (dict["title"] as? String)
                ?? Self.defaultTitle(kind: kind, dict: dict)
            let detail = Self.detail(kind: kind, dict: dict)
            let createdAt = Self.dateValue(
                dict["created_at"]
                    ?? dict["createdAt"]
                    ?? dict["timestamp"]
                    ?? dict["time"]
            )
            let options: [FeedTUIOption] = (dict["question_options"] as? [[String: Any]])?.compactMap { option in
                guard let id = option["id"] as? String,
                      let label = option["label"] as? String else {
                    return nil
                }
                return FeedTUIOption(id: id, label: label)
            } ?? []
            let questions = Self.questions(dict: dict, fallbackOptions: options)
            return FeedTUIItem(
                id: id,
                requestId: dict["request_id"] as? String,
                workstreamId: workstreamId,
                source: source,
                kind: kind,
                status: status,
                createdAt: createdAt,
                title: title,
                detail: detail,
                toolInputJSON: (dict["tool_input"] as? String) ?? "",
                toolInputCapabilitiesJSON: (dict["tool_input_capabilities"] as? String)
                    ?? (dict["tool_input"] as? String)
                    ?? "",
                defaultMode: dict["default_mode"] as? String,
                questionMultiSelect: (dict["question_multi_select"] as? Bool) ?? false,
                questionOptions: options,
                questions: questions
            )
        }

        private static func questions(dict: [String: Any], fallbackOptions: [FeedTUIOption]) -> [FeedTUIQuestion] {
            if let rawQuestions = dict["questions"] as? [[String: Any]] {
                let parsed = rawQuestions.enumerated().compactMap { index, raw -> FeedTUIQuestion? in
                    let prompt = (raw["prompt"] as? String)
                        ?? (raw["question"] as? String)
                        ?? (raw["header"] as? String)
                        ?? ""
                    let options = (raw["options"] as? [[String: Any]])?.compactMap { option -> FeedTUIOption? in
                        guard let id = option["id"] as? String,
                              let label = option["label"] as? String else {
                            return nil
                        }
                        return FeedTUIOption(id: id, label: label)
                    } ?? []
                    guard !prompt.isEmpty || !options.isEmpty else { return nil }
                    return FeedTUIQuestion(
                        id: (raw["id"] as? String) ?? "question-\(index + 1)",
                        prompt: prompt,
                        multiSelect: (raw["multi_select"] as? Bool) ?? (raw["multiSelect"] as? Bool) ?? false,
                        options: options
                    )
                }
                if !parsed.isEmpty {
                    return parsed
                }
            }
            let prompt = (dict["question_prompt"] as? String)
                ?? (dict["title"] as? String)
                ?? "Answer the agent question."
            return [
                FeedTUIQuestion(
                    id: "question-1",
                    prompt: prompt,
                    multiSelect: (dict["question_multi_select"] as? Bool) ?? false,
                    options: fallbackOptions
                )
            ]
        }

        private static func defaultTitle(kind: String, dict: [String: Any]) -> String {
            switch kind {
            case "permissionRequest":
                return "Permission: \((dict["tool_name"] as? String) ?? "tool")"
            case "exitPlan":
                return "Plan"
            case "question":
                return "Question"
            default:
                return kind
            }
        }

        private static func detail(kind: String, dict: [String: Any]) -> String {
            switch kind {
            case "permissionRequest":
                let tool = (dict["tool_name"] as? String) ?? "tool"
                let input = (dict["tool_input"] as? String) ?? ""
                return input.isEmpty ? tool : "\(tool): \(input)"
            case "exitPlan":
                return (dict["plan_summary"] as? String)
                    ?? (dict["plan"] as? String)
                    ?? "Review the proposed plan"
            case "question":
                return (dict["question_prompt"] as? String) ?? "Answer the agent question"
            default:
                return (dict["text"] as? String)
                    ?? (dict["reason"] as? String)
                    ?? ((dict["cwd"] as? String) ?? "")
            }
        }

        private static func dateValue(_ rawValue: Any?) -> Date? {
            if let date = rawValue as? Date {
                return date
            }

            if let number = rawValue as? NSNumber {
                return dateFromTimeInterval(number.doubleValue)
            }

            if let value = rawValue as? Double {
                return dateFromTimeInterval(value)
            }

            if let value = rawValue as? Int {
                return dateFromTimeInterval(Double(value))
            }

            guard let value = rawValue as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }

            let isoFormatter = ISO8601DateFormatter()
            if let date = isoFormatter.date(from: value) {
                return date
            }

            let fractionalFormatter = ISO8601DateFormatter()
            fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractionalFormatter.date(from: value) {
                return date
            }

            if let numericValue = Double(value) {
                return dateFromTimeInterval(numericValue)
            }

            return nil
        }

        private static func dateFromTimeInterval(_ value: Double) -> Date? {
            guard value.isFinite, value > 0 else { return nil }
            let seconds = value > 10_000_000_000 ? value / 1_000 : value
            return Date(timeIntervalSince1970: seconds)
        }
    }

    private enum FeedTUIKey: Equatable {
        case tick
        case up
        case down
        case enter
        case quit
        case refresh
        case deny
        case feedback
        case once
        case always
        case all
        case bypass
        case manual
        case autoAccept
        case ultraplan
        case number(Int)
        case ignored
    }

    private static let openTUIFeedCoreVersion = "0.1.106"

    private enum FeedTUIImplementation {
        case automatic
        case openTUI
        case legacy
        case help
    }

    private func runFeedTUI(arguments: [String], socketPath: String, socketPassword: String?) throws {
        let resolvedSocketPassword = SocketPasswordResolver.resolve(
            explicit: socketPassword,
            socketPath: socketPath
        )
        let implementation = try parseFeedTUIImplementation(arguments: arguments)
        if implementation == .help { return }
        if implementation == .legacy || ProcessInfo.processInfo.environment["CMUX_FEED_TUI_LEGACY"] == "1" {
            try runLegacyFeedTUI(socketPath: socketPath, socketPassword: resolvedSocketPassword)
            return
        }
        if implementation == .openTUI {
            try runOpenTUIFeedTUI(socketPath: socketPath, socketPassword: resolvedSocketPassword)
            return
        }

        do {
            try runOpenTUIFeedTUI(socketPath: socketPath, socketPassword: resolvedSocketPassword)
        } catch {
            cliWriteStderr("cmux feed tui: OpenTUI unavailable (\(error)); falling back to legacy TUI.\n")
            try runLegacyFeedTUI(socketPath: socketPath, socketPassword: resolvedSocketPassword)
        }
    }

    private func parseFeedTUIImplementation(arguments: [String]) throws -> FeedTUIImplementation {
        var implementation = FeedTUIImplementation.automatic
        for argument in arguments {
            switch argument {
            case "--opentui":
                guard implementation != .legacy else {
                    throw CLIError(message: "cmux feed tui: choose only one TUI implementation")
                }
                implementation = .openTUI
            case "--legacy":
                guard implementation != .openTUI else {
                    throw CLIError(message: "cmux feed tui: choose only one TUI implementation")
                }
                implementation = .legacy
            case "--help", "-h":
                print("Usage: cmux feed tui [--opentui|--legacy]")
                return .help
            default:
                throw CLIError(message: "cmux feed tui: unknown argument \(argument)")
            }
        }
        return implementation
    }

    private func runOpenTUIFeedTUI(socketPath: String, socketPassword: String?) throws {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            throw CLIError(message: "cmux feed tui requires an interactive terminal")
        }
        guard let bunPath = resolveBunExecutable() else {
            throw CLIError(message: "Bun is required for the OpenTUI Feed")
        }

        cliWriteStderr("cmux feed tui: preparing OpenTUI Feed...\n")
        let appDirectory = try prepareOpenTUIFeedApp(bunPath: bunPath)
        let sourceURL = appDirectory.appendingPathComponent("index.ts", isDirectory: false)
        cliWriteStderr("cmux feed tui: starting OpenTUI Feed.\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bunPath)
        process.arguments = [sourceURL.path]
        process.currentDirectoryURL = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        var environment = ProcessInfo.processInfo.environment
        environment["CMUX_SOCKET_PATH"] = socketPath; environment.removeValue(forKey: "CMUX_SOCKET")
        if let socketPassword {
            environment["CMUX_SOCKET_PASSWORD"] = socketPassword
        }
        environment["OTUI_USE_CONSOLE"] = environment["OTUI_USE_CONSOLE"] ?? "0"
        environment["OTUI_USE_ALTERNATE_SCREEN"] = "1"
        environment["CMUX_FEED_TUI_PATH"] = "opentui"
        process.environment = environment
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        let originalForegroundProcessGroup = tcgetpgrp(STDIN_FILENO)
        var didForegroundChild = false
        try cliRunProcess(process)
        if originalForegroundProcessGroup > 0 {
            let childProcessGroup = getpgid(process.processIdentifier)
            if childProcessGroup > 0 && childProcessGroup != originalForegroundProcessGroup {
                try setTerminalForegroundProcessGroup(childProcessGroup)
                _ = Darwin.kill(-childProcessGroup, SIGCONT)
                didForegroundChild = true
            }
        }
        defer {
            if didForegroundChild {
                try? setTerminalForegroundProcessGroup(originalForegroundProcessGroup)
            }
        }
        process.waitUntilExit()
        if process.terminationStatus == 0 || process.terminationStatus == 130 || (process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGINT) { return }
        throw CLIError(message: "OpenTUI Feed exited with status \(process.terminationStatus)")
    }

    func setTerminalForegroundProcessGroup(_ processGroup: pid_t) throws {
        let previousHandler = signal(SIGTTOU, SIG_IGN)
        defer { _ = signal(SIGTTOU, previousHandler) }
        guard tcsetpgrp(STDIN_FILENO, processGroup) == 0 else {
            throw CLIError(message: "cmux feed tui: failed to foreground OpenTUI process: \(String(cString: strerror(errno)))")
        }
    }

    private func resolveBunExecutable() -> String? {
        if let path = ProcessInfo.processInfo.environment["CMUX_FEED_TUI_BUN_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty,
           FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/bun"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        let homePath = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        for path in [
            "\(homePath)/.bun/bin/bun",
            "\(homePath)/.local/bin/bun",
            "/opt/homebrew/bin/bun",
            "/usr/local/bin/bun",
        ] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func prepareOpenTUIFeedApp(bunPath: String) throws -> URL {
        let fileManager = FileManager.default
        let homePath = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let appDirectory = URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("feed-tui-opentui", isDirectory: true)
        try fileManager.createDirectory(at: appDirectory, withIntermediateDirectories: true)

        let packageURL = appDirectory.appendingPathComponent("package.json", isDirectory: false)
        let sourceURL = appDirectory.appendingPathComponent("index.ts", isDirectory: false)
        let packageSource = """
        {
          "private": true,
          "type": "module",
          "dependencies": {
            "@opentui/core": "\(Self.openTUIFeedCoreVersion)"
          }
        }
        """
        try writeFileIfChanged(packageSource, to: packageURL)
        try writeFileIfChanged(try bundledOpenTUIFeedSource(), to: sourceURL)

        let installedPackageURL = appDirectory
            .appendingPathComponent("node_modules", isDirectory: true)
            .appendingPathComponent("@opentui", isDirectory: true)
            .appendingPathComponent("core", isDirectory: true)
            .appendingPathComponent("package.json", isDirectory: false)
        if !fileManager.fileExists(atPath: installedPackageURL.path)
            || installedOpenTUIVersion(at: installedPackageURL) != Self.openTUIFeedCoreVersion {
            cliWriteStderr("cmux feed tui: installing @opentui/core \(Self.openTUIFeedCoreVersion)...\n")
            try installOpenTUIFeedDependencies(bunPath: bunPath, appDirectory: appDirectory)
        }
        return appDirectory
    }

    private func bundledOpenTUIFeedSource() throws -> String {
        let fileManager = FileManager.default
        if let resourceURL = Bundle.main.resourceURL {
            let url = resourceURL
                .appendingPathComponent("feed-tui", isDirectory: true)
                .appendingPathComponent("index.ts", isDirectory: false)
            if fileManager.fileExists(atPath: url.path),
               let contents = try? String(contentsOf: url, encoding: .utf8) {
                return contents
            }
        }

        let devURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("feed-tui", isDirectory: true)
            .appendingPathComponent("index.ts", isDirectory: false)
        if fileManager.fileExists(atPath: devURL.path),
           let contents = try? String(contentsOf: devURL, encoding: .utf8) {
            return contents
        }

        throw CLIError(message: "bundled OpenTUI Feed source not found")
    }

    private func writeFileIfChanged(_ contents: String, to url: URL) throws {
        let existing = try? String(contentsOf: url, encoding: .utf8)
        guard existing != contents else { return }
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func installedOpenTUIVersion(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? String else {
            return nil
        }
        return version
    }

    private func installOpenTUIFeedDependencies(bunPath: String, appDirectory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bunPath)
        process.arguments = ["install", "--silent"]
        process.currentDirectoryURL = appDirectory
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        var stdoutData = Data()
        var stderrData = Data()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutData = stdoutHandle.readDataToEndOfFileOrEmpty()
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = stderrHandle.readDataToEndOfFileOrEmpty()
            drainGroup.leave()
        }

        try cliRunProcess(process)
        process.waitUntilExit()
        drainGroup.wait()
        guard process.terminationStatus == 0 else {
            let stderrText = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let stdoutText = String(data: stdoutData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw CLIError(message: stderrText.isEmpty ? (stdoutText.isEmpty ? "bun install failed" : stdoutText) : stderrText)
        }
    }

    private func runLegacyFeedTUI(socketPath: String, socketPassword: String?) throws {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            throw CLIError(message: "cmux feed tui requires an interactive terminal")
        }

        let client = SocketClient(path: socketPath)
        try client.connect()
        try authenticateClientIfNeeded(client, explicitPassword: socketPassword, socketPath: socketPath)

        var rawMode = TerminalRawMode()
        guard rawMode != nil else {
            throw CLIError(message: "Failed to enter terminal raw mode")
        }

        print("\u{001B}[?1049h\u{001B}[?25l", terminator: "")
        defer {
            rawMode?.restore()
            print("\u{001B}[?25h\u{001B}[?1049l", terminator: "")
            fflush(stdout)
        }

        var selectedIndex = 0
        var selectedItemID: String?
        var scrollOffset = 0
        var statusLine = ""
        var selectedQuestionOptions: [String: Set<String>] = [:]
        var didWriteReadyMarker = false
        while true {
            let items = try feedTUIItems(client: client)
            if let selectedItemID,
               let updatedIndex = items.firstIndex(where: { $0.id == selectedItemID }) {
                selectedIndex = updatedIndex
            } else if selectedIndex >= items.count {
                selectedIndex = max(items.count - 1, 0)
            }
            selectedItemID = feedTUIItem(in: items, at: selectedIndex)?.id
            scrollOffset = adjustedFeedTUIScrollOffset(
                itemCount: items.count,
                selectedIndex: selectedIndex,
                scrollOffset: scrollOffset
            )
            renderFeedTUI(
                items: items,
                selectedIndex: selectedIndex,
                scrollOffset: scrollOffset,
                statusLine: statusLine
            )
            if !didWriteReadyMarker {
                writeFeedTUIReadyMarker(stage: "legacy-ready")
                didWriteReadyMarker = true
            }
            statusLine = ""

            let key = readFeedTUIKey(timeoutMilliseconds: 1_000)
            switch key {
            case .tick:
                continue
            case .up:
                selectedIndex = max(selectedIndex - 1, 0)
                selectedItemID = feedTUIItem(in: items, at: selectedIndex)?.id
            case .down:
                selectedIndex = min(selectedIndex + 1, max(items.count - 1, 0))
                selectedItemID = feedTUIItem(in: items, at: selectedIndex)?.id
            case .refresh:
                continue
            case .quit:
                return
            case .enter:
                if let item = feedTUIItem(in: items, at: selectedIndex) {
                    statusLine = try resolveFeedTUIItem(
                        item,
                        key: .enter,
                        client: client,
                        rawMode: &rawMode,
                        selectedQuestionOptions: &selectedQuestionOptions
                    )
                }
            case .deny:
                if let item = feedTUIItem(in: items, at: selectedIndex) {
                    statusLine = try resolveFeedTUIItem(
                        item,
                        key: .deny,
                        client: client,
                        rawMode: &rawMode,
                        selectedQuestionOptions: &selectedQuestionOptions
                    )
                }
            case .feedback:
                if let item = feedTUIItem(in: items, at: selectedIndex) {
                    statusLine = try resolveFeedTUIItem(
                        item,
                        key: .feedback,
                        client: client,
                        rawMode: &rawMode,
                        selectedQuestionOptions: &selectedQuestionOptions
                    )
                }
            case .once, .always, .all, .bypass, .manual, .autoAccept, .ultraplan, .number(_):
                if let item = feedTUIItem(in: items, at: selectedIndex) {
                    statusLine = try resolveFeedTUIItem(
                        item,
                        key: key,
                        client: client,
                        rawMode: &rawMode,
                        selectedQuestionOptions: &selectedQuestionOptions
                    )
                }
            case .ignored:
                continue
            }
        }
    }

    private func writeFeedTUIReadyMarker(stage: String) {
        guard let path = ProcessInfo.processInfo.environment["CMUX_FEED_TUI_READY_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            return
        }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let payload = """
        {"stage":"\(stage)","pid":"\(getpid())","time":"\(Date().timeIntervalSince1970)"}
        """
        try? payload.write(to: url, atomically: true, encoding: .utf8)
    }

    private func feedTUIItems(client: SocketClient) throws -> [FeedTUIItem] {
        let payload = try client.sendV2(method: "feed.list", params: ["pending_only": true])
        let rawItems = payload["items"] as? [[String: Any]] ?? []
        return rawItems.compactMap(FeedTUIItem.parse)
            .filter(\.canResolve)
            .sorted { lhs, rhs in
                switch (lhs.createdAt, rhs.createdAt) {
                case (.some(let lhsDate), .some(let rhsDate)) where lhsDate != rhsDate:
                    return lhsDate > rhsDate
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    return lhs.id > rhs.id
                }
            }
    }

    private func feedTUIItem(in items: [FeedTUIItem], at index: Int) -> FeedTUIItem? {
        guard index >= 0, index < items.count else { return nil }
        return items[index]
    }

    private func feedTUIOption(in options: [FeedTUIOption], at index: Int) -> FeedTUIOption? {
        guard index >= 0, index < options.count else { return nil }
        return options[index]
    }

    private struct FeedTUILayout {
        let width: Int
        let rows: Int

        let headerRows = 3
        let footerRows = 2
        let cardRows = 5

        var visibleItemCount: Int {
            max((rows - headerRows - footerRows) / cardRows, 1)
        }
    }

    private func adjustedFeedTUIScrollOffset(
        itemCount: Int,
        selectedIndex: Int,
        scrollOffset: Int
    ) -> Int {
        guard itemCount > 0 else { return 0 }
        let size = Self.currentCLITerminalSize()
        let layout = FeedTUILayout(width: max(size.cols, 1), rows: max(size.rows, 1))
        let visibleCount = layout.visibleItemCount
        let maxOffset = max(itemCount - visibleCount, 0)
        if selectedIndex < scrollOffset {
            return max(selectedIndex, 0)
        }
        if selectedIndex >= scrollOffset + visibleCount {
            return min(selectedIndex - visibleCount + 1, maxOffset)
        }
        return min(max(scrollOffset, 0), maxOffset)
    }

    private func renderFeedTUI(
        items: [FeedTUIItem],
        selectedIndex: Int,
        scrollOffset: Int,
        statusLine: String
    ) {
        let size = Self.currentCLITerminalSize()
        let layout = FeedTUILayout(width: max(size.cols, 1), rows: max(size.rows, 1))
        let width = layout.width
        let pendingCount = items.filter(\.isPending).count
        let visibleStart = items.isEmpty ? 0 : min(scrollOffset + 1, items.count)
        let visibleEnd = min(scrollOffset + layout.visibleItemCount, items.count)

        print("\u{001B}[2J\u{001B}[H", terminator: "")
        print(feedTUILine(
            "cmux Dock Feed  latest first  \(pendingCount) pending  \(items.count) total  \(visibleStart)-\(visibleEnd)",
            width: width
        ))
        print(feedTUILine(
            "j/k arrows move  enter default  d deny  f replan  r refresh  q quit",
            width: width
        ))
        print(feedTUISeparator(width: width))

        if items.isEmpty {
            print(feedTUILine("No feed items yet.", width: width))
        } else {
            for visibleIndex in 0..<layout.visibleItemCount {
                let itemIndex = scrollOffset + visibleIndex
                guard itemIndex < items.count else {
                    for _ in 0..<layout.cardRows {
                        print(feedTUILine("", width: width))
                    }
                    continue
                }
                let item = items[itemIndex]
                let selected = itemIndex == selectedIndex
                renderFeedTUICard(item, selected: selected, width: width)
            }
        }

        let footerTop = max(layout.rows - 1, 1)
        print("\u{001B}[\(footerTop);1H", terminator: "")
        print(feedTUISeparator(width: width), terminator: "")
        print("\u{001B}[\(layout.rows);1H", terminator: "")
        let footer = statusLine.isEmpty ? selectedHelp(feedTUIItem(in: items, at: selectedIndex)) : statusLine
        print(feedTUILine(footer, width: width), terminator: "")
        fflush(stdout)
    }

    private func renderFeedTUICard(_ item: FeedTUIItem, selected: Bool, width: Int) {
        let status = item.isPending ? "[PENDING]" : "[\(item.status.uppercased())]"
        let time = relativeFeedTUITime(since: item.createdAt)
        let kind = feedTUIKindLabel(item.kind)
        let source = sanitizedTerminalText(item.source)
        let marker = selected ? ">" : " "
        let metaSuffix = time.isEmpty ? kind : "\(kind)  \(time)"
        let detailLines = wrappedTerminalLines(item.detail, width: max(width - 4, 1), maxLines: 2)
        let firstDetailLine = detailLines.indices.contains(0) ? detailLines[0] : ""
        let secondDetailLine = detailLines.indices.contains(1) ? detailLines[1] : ""

        print(feedTUILine("\(marker) \(status) @\(source)  \(metaSuffix)", width: width, highlighted: selected))
        print(feedTUILine("  \(item.title)", width: width, highlighted: selected))
        print(feedTUILine("  \(firstDetailLine)", width: width, highlighted: selected))
        print(feedTUILine("  \(secondDetailLine)", width: width, highlighted: selected))
        print(feedTUISeparator(width: width))
    }

    private func feedTUIKindLabel(_ kind: String) -> String {
        switch kind {
        case "permissionRequest":
            return "permission"
        case "exitPlan":
            return "plan"
        case "question":
            return "question"
        default:
            return kind
        }
    }

    private func relativeFeedTUITime(since date: Date?) -> String {
        guard let date else { return "" }
        let seconds = max(Int(Date().timeIntervalSince(date)), 0)
        if seconds < 60 {
            return "\(seconds)s"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h"
        }
        return "\(hours / 24)d"
    }

    private func selectedHelp(_ item: FeedTUIItem?) -> String {
        guard let item else { return "No selection" }
        guard item.canResolve else { return "Resolved or informational item" }
        switch item.kind {
        case "permissionRequest":
            let supportsOnce = feedTUISourceSupportsOncePermissionMode(
                item.source,
                toolInputJSON: item.toolInputCapabilitiesJSON
            )
            let supportsAlways = feedTUISourceSupportsAlwaysPermissionMode(
                item.source,
                toolInputJSON: item.toolInputCapabilitiesJSON
            )
            let supportsAll = feedTUISourceSupportsAllPermissionMode(
                item.source,
                toolInputJSON: item.toolInputCapabilitiesJSON
            )
            var actions: [String] = []
            if supportsOnce { actions.append("Enter/o once") }
            if supportsAlways { actions.append("a always") }
            if supportsAll { actions.append("l all tools") }
            if feedTUISourceSupportsBypassPermissions(item.source) { actions.append("b bypass") }
            actions.append("d deny")
            return "Permission: \(actions.joined(separator: ", "))"
        case "exitPlan":
            if !feedTUISourceSupportsBypassPermissions(item.source) {
                return "Plan: Enter default, a auto, m manual, u ultraplan, f replan, d deny"
            }
            return "Plan: Enter default, a auto, m manual, u ultraplan, b bypass, f replan, d deny"
        case "question":
            let questionCount = max(item.questions.count, 1)
            let firstQuestion = item.questions.first
            let optionText = (firstQuestion?.options ?? item.questionOptions).enumerated().map { index, option in
                "\(index + 1)=\(option.label)"
            }.joined(separator: "  ")
            if questionCount > 1 {
                return "Question: Enter sends defaults for \(questionCount) prompts"
            }
            if optionText.isEmpty {
                return "Question: Enter sends an empty answer"
            }
            let suffix = (firstQuestion?.multiSelect ?? item.questionMultiSelect) ? "  Enter sends selected options" : ""
            return "Question: \(optionText)\(suffix)"
        default:
            return ""
        }
    }

    private func feedTUISourceSupportsOncePermissionMode(_ source: String, toolInputJSON: String?) -> Bool {
        CMUXCLI.feedSourceSupportsOncePermissionMode(source, toolInputJSON: toolInputJSON)
    }

    private func feedTUISourceSupportsAlwaysPermissionMode(_ source: String, toolInputJSON: String?) -> Bool {
        CMUXCLI.feedSourceSupportsAlwaysPermissionMode(source, toolInputJSON: toolInputJSON)
    }

    private func feedTUISourceSupportsAllPermissionMode(_ source: String, toolInputJSON: String?) -> Bool {
        CMUXCLI.feedSourceSupportsAllPermissionMode(source, toolInputJSON: toolInputJSON)
    }

    private func feedTUISourceSupportsBypassPermissions(_ source: String) -> Bool {
        CMUXCLI.feedSourceSupportsBypassPermissions(source)
    }

    static func feedSourceSupportsPersistentPermissionModes(_ source: String) -> Bool {
        false
    }

    static func feedSourceSupportsOncePermissionMode(_ source: String, toolInputJSON: String?) -> Bool {
        false
    }

    static func feedSourceSupportsAlwaysPermissionMode(_ source: String, toolInputJSON: String?) -> Bool {
        false
    }

    static func feedSourceSupportsAllPermissionMode(_ source: String, toolInputJSON: String?) -> Bool {
        false
    }

    static func feedSourceSupportsBypassPermissions(_ source: String) -> Bool {
        false
    }

    private func resolveFeedTUIItem(
        _ item: FeedTUIItem,
        key: FeedTUIKey,
        client: SocketClient,
        rawMode: inout TerminalRawMode?,
        selectedQuestionOptions: inout [String: Set<String>]
    ) throws -> String {
        guard item.canResolve, let requestId = item.requestId else {
            return "No pending action for selected item"
        }

        switch item.kind {
        case "permissionRequest":
            let mode: String
            switch key {
            case .enter where feedTUISourceSupportsOncePermissionMode(
                item.source,
                toolInputJSON: item.toolInputCapabilitiesJSON
            ),
            .once where feedTUISourceSupportsOncePermissionMode(
                item.source,
                toolInputJSON: item.toolInputCapabilitiesJSON
            ):
                mode = "once"
            case .always where feedTUISourceSupportsAlwaysPermissionMode(
                item.source,
                toolInputJSON: item.toolInputCapabilitiesJSON
            ):
                mode = "always"
            case .all where feedTUISourceSupportsAllPermissionMode(
                item.source,
                toolInputJSON: item.toolInputCapabilitiesJSON
            ):
                mode = "all"
            case .bypass where feedTUISourceSupportsBypassPermissions(item.source):
                mode = "bypass"
            case .deny:
                mode = "deny"
            default:
                return "Key is not available for permission requests"
            }
            _ = try client.sendV2(
                method: "feed.permission.reply",
                params: ["request_id": requestId, "mode": mode]
            )
            return "Permission \(mode) sent"
        case "exitPlan":
            if key == .feedback {
                let feedback = readFeedTUIFeedbackPrompt(rawMode: &rawMode)
                guard !feedback.isEmpty else { return "Replan cancelled" }
                _ = try client.sendV2(
                    method: "feed.exit_plan.reply",
                    params: ["request_id": requestId, "mode": "deny", "feedback": feedback]
                )
                return "Replan feedback sent"
            }

            let mode: String
            switch key {
            case .enter:
                mode = item.defaultMode ?? "manual"
            case .autoAccept, .always:
                mode = "autoAccept"
            case .manual:
                mode = "manual"
            case .ultraplan:
                mode = "ultraplan"
            case .bypass where feedTUISourceSupportsBypassPermissions(item.source):
                mode = "bypassPermissions"
            case .deny:
                mode = "deny"
            default:
                return "Key is not available for plans"
            }
            _ = try client.sendV2(
                method: "feed.exit_plan.reply",
                params: ["request_id": requestId, "mode": mode]
            )
            return "Plan \(mode) sent"
        case "question":
            let primaryQuestion = item.questions.first
            let primaryOptions = primaryQuestion?.options ?? item.questionOptions
            let primaryMultiSelect = primaryQuestion?.multiSelect ?? item.questionMultiSelect
            if primaryOptions.isEmpty {
                guard key == .enter else {
                    return "Question has no selectable options"
                }
                _ = try client.sendV2(
                    method: "feed.question.reply",
                    params: ["request_id": requestId, "selections": [] as [String]]
                )
                return "Question answer sent"
            }

            if item.questions.count > 1, key == .enter {
                let selections = item.questions.map { question in
                    question.options.first?.label ?? ""
                }
                _ = try client.sendV2(
                    method: "feed.question.reply",
                    params: ["request_id": requestId, "selections": selections]
                )
                return "Question answer sent"
            }

            if primaryMultiSelect {
                switch key {
                case .number(let index):
                    guard let option = feedTUIOption(in: primaryOptions, at: index - 1) else {
                        return "No option \(index)"
                    }
                    var selections = selectedQuestionOptions[requestId] ?? Set<String>()
                    if selections.contains(option.id) {
                        selections.remove(option.id)
                        selectedQuestionOptions[requestId] = selections
                        return "Unselected: \(option.label)"
                    }
                    selections.insert(option.id)
                    selectedQuestionOptions[requestId] = selections
                    return "Selected: \(option.label)"
                case .enter:
                    let selected = selectedQuestionOptions[requestId] ?? Set<String>()
                    let selections = primaryOptions
                        .filter { selected.contains($0.id) }
                        .map(\.label)
                    _ = try client.sendV2(
                        method: "feed.question.reply",
                        params: ["request_id": requestId, "selections": selections]
                    )
                    selectedQuestionOptions.removeValue(forKey: requestId)
                    return selections.isEmpty ? "Question answer sent with no selections" : "Question answer sent"
                default:
                    return "Key is not available for questions"
                }
            }

            let option: FeedTUIOption?
            switch key {
            case .number(let index):
                option = feedTUIOption(in: primaryOptions, at: index - 1)
            case .enter:
                option = primaryOptions.first
            default:
                return "Key is not available for questions"
            }
            guard let option else {
                return "No question option available"
            }
            _ = try client.sendV2(
                method: "feed.question.reply",
                params: ["request_id": requestId, "selections": [option.label]]
            )
            return "Question answer sent: \(option.label)"
        default:
            return "Unsupported feed item"
        }
    }

    private func readFeedTUIFeedbackPrompt(rawMode: inout TerminalRawMode?) -> String {
        rawMode?.restore()
        print("\u{001B}[2J\u{001B}[H", terminator: "")
        print("Tell the agent what to change, then press Return.")
        print("> ", terminator: "")
        fflush(stdout)
        let value = readLine() ?? ""
        guard let restoredRawMode = TerminalRawMode() else {
            return ""
        }
        rawMode = restoredRawMode
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readFeedTUIKey(timeoutMilliseconds: Int32? = nil) -> FeedTUIKey {
        if let timeoutMilliseconds {
            while true {
                var descriptor = pollfd(
                    fd: STDIN_FILENO,
                    events: Int16(POLLIN | POLLHUP | POLLERR),
                    revents: 0
                )
                let ready = Darwin.poll(&descriptor, 1, timeoutMilliseconds)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return .ignored
                }
                if ready == 0 {
                    return .tick
                }
                if descriptor.revents & Int16(POLLHUP) != 0 {
                    return .quit
                }
                if descriptor.revents & Int16(POLLIN) == 0 {
                    return .ignored
                }
                break
            }
        }

        var byte: UInt8 = 0
        while true {
            let count = Darwin.read(STDIN_FILENO, &byte, 1)
            if count < 0 {
                if errno == EINTR { continue }
                return .ignored
            }
            if count == 0 { return .quit }
            break
        }

        switch byte {
        case 3:
            return .quit
        case 10, 13:
            return .enter
        case 27:
            guard let first = readFeedTUIByteIfReady(timeoutMilliseconds: 25),
                  let second = readFeedTUIByteIfReady(timeoutMilliseconds: 25),
                  first == 91 else {
                return .ignored
            }
            switch second {
            case 65: return .up
            case 66: return .down
            default: return .ignored
            }
        case 106, 74:
            return .down
        case 107, 75:
            return .up
        case 113, 81:
            return .quit
        case 114, 82:
            return .refresh
        case 100, 68:
            return .deny
        case 102, 70:
            return .feedback
        case 111, 79:
            return .once
        case 97, 65:
            return .always
        case 108, 76:
            return .all
        case 98, 66:
            return .bypass
        case 109, 77:
            return .manual
        case 117, 85:
            return .ultraplan
        case 49...57:
            return .number(Int(byte - 48))
        case 48:
            return .number(10)
        default:
            return .ignored
        }
    }

    private func readFeedTUIByteIfReady(timeoutMilliseconds: Int32) -> UInt8? {
        while true {
            var descriptor = pollfd(
                fd: STDIN_FILENO,
                events: Int16(POLLIN | POLLHUP | POLLERR),
                revents: 0
            )
            let ready = Darwin.poll(&descriptor, 1, timeoutMilliseconds)
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else {
                return nil
            }
            var byte: UInt8 = 0
            let count = Darwin.read(STDIN_FILENO, &byte, 1)
            return count == 1 ? byte : nil
        }
    }

    static func currentCLITerminalSize() -> (cols: Int, rows: Int) {
        var size = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0,
           size.ws_col > 0,
           size.ws_row > 0 {
            return (Int(size.ws_col), Int(size.ws_row))
        }
        return (80, 24)
    }

    private func feedTUISeparator(width: Int) -> String {
        String(repeating: "-", count: max(width, 0))
    }

    private func feedTUILine(
        _ value: String,
        width: Int,
        highlighted: Bool = false
    ) -> String {
        let line = paddedTerminalLine(truncateForTerminal(value, width: width), width: width)
        guard highlighted else { return line }
        return "\u{001B}[7m\(line)\u{001B}[0m"
    }

    private func paddedTerminalLine(_ value: String, width: Int) -> String {
        guard width > 0 else { return "" }
        if value.count >= width {
            return value
        }
        return value + String(repeating: " ", count: width - value.count)
    }

    private func wrappedTerminalLines(_ value: String, width: Int, maxLines: Int) -> [String] {
        guard maxLines > 0 else { return [] }
        guard width > 0 else { return Array(repeating: "", count: maxLines) }

        var remainder = sanitizedTerminalText(value)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = []

        while lines.count < maxLines, !remainder.isEmpty {
            if remainder.count <= width {
                lines.append(remainder)
                remainder = ""
                break
            }

            let limitIndex = remainder.index(remainder.startIndex, offsetBy: width)
            let candidate = remainder[..<limitIndex]
            if let splitIndex = candidate.lastIndex(of: " ") {
                let line = String(remainder[..<splitIndex])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append(line.isEmpty ? String(candidate) : line)
                remainder = String(remainder[splitIndex...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                lines.append(String(candidate))
                remainder = String(remainder[limitIndex...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if !remainder.isEmpty, !lines.isEmpty {
            lines[lines.count - 1] = truncateForTerminal("\(lines[lines.count - 1]) ...", width: width)
        }

        while lines.count < maxLines {
            lines.append("")
        }
        return lines
    }

    private func sanitizedTerminalText(_ value: String) -> String {
        var output = ""
        for scalar in value.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) {
                output.append(" ")
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
            .replacingOccurrences(of: "\u{001B}", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
    }

    private func truncateForTerminal(_ value: String, width: Int) -> String {
        guard width > 0 else { return "" }
        let sanitized = sanitizedTerminalText(value)
        if sanitized.count <= width { return sanitized }
        let suffix = "..."
        guard width > suffix.count else {
            let end = sanitized.index(sanitized.startIndex, offsetBy: width)
            return String(sanitized[..<end])
        }
        let end = sanitized.index(sanitized.startIndex, offsetBy: width - suffix.count)
        return String(sanitized[..<end]) + suffix
    }

    private func runFeedClear() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = home
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("workstream.jsonl", isDirectory: false)
        let fm = FileManager.default
        guard fm.fileExists(atPath: path.path) else {
            print("No Feed history to clear (\(path.path) does not exist).")
            return
        }
        let skipConfirm = ProcessInfo.processInfo.arguments.contains("--yes")
            || ProcessInfo.processInfo.arguments.contains("-y")
        if !skipConfirm {
            print("This will permanently delete \(path.path). Proceed? [y/N] ", terminator: "")
            guard readLine()?.lowercased().hasPrefix("y") == true else {
                print("Aborted.")
                return
            }
        }
        try fm.removeItem(at: path)
        print("Cleared \(path.path)")
    }

    // MARK: - OpenCode plugin install

    /// Marker matching the `// cmux-feed-plugin-marker` line emitted at
    /// the top of the generated plugin JS. Lets us detect our own
    /// plugin file and upgrade/uninstall without touching user plugins.
    private static let openCodePluginMarker = "cmux-feed-plugin-marker"

    func versionSummary() -> String {
        let info = resolvedVersionInfo()
        let commit = info["CMUXCommit"].flatMap { normalizedCommitHash($0) }
        let baseSummary: String
        if let version = info["CFBundleShortVersionString"], let build = info["CFBundleVersion"] {
            baseSummary = "cmux \(version) (\(build))"
        } else if let version = info["CFBundleShortVersionString"] {
            baseSummary = "cmux \(version)"
        } else if let build = info["CFBundleVersion"] {
            baseSummary = "cmux build \(build)"
        } else {
            baseSummary = "cmux version unknown"
        }
        guard let commit else { return baseSummary }
        return "\(baseSummary) [\(commit)]"
    }

    private func printWelcome() {
        let reset = "\u{001B}[0m"
        let bold = "\u{001B}[1m"
        func trueColor(_ red: Int, _ green: Int, _ blue: Int) -> String {
            "\u{001B}[38;2;\(red);\(green);\(blue)m"
        }

        let isDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"

        let c1 = trueColor(0, 212, 255)
        let c2 = trueColor(24, 181, 250)
        let c3 = trueColor(48, 150, 245)
        let c4 = trueColor(72, 119, 241)
        let c5 = trueColor(96, 88, 239)
        let c6 = trueColor(110, 73, 238)
        let c7 = trueColor(124, 58, 237)

        let tagline: String
        let subdued: String

        if isDark {
            tagline = trueColor(130, 130, 140)
            subdued = "\u{001B}[2m"
        } else {
            tagline = trueColor(90, 90, 98)
            subdued = trueColor(100, 100, 108)
        }

        let logo = """
        \(c1)  ::\(reset)
        \(c2)    ::::\(reset)              \(c1)c\(c2)m\(c3)u\(c7)x\(reset)
        \(c3)      ::::::\(reset)
        \(c4)        ::::::\(reset)        \(tagline)the open source terminal\(reset)
        \(c5)      ::::::\(reset)          \(tagline)built for coding agents\(reset)
        \(c6)    ::::\(reset)
        \(c7)  ::\(reset)
        """

        let shortcuts = """
          \(bold)Shortcuts\(reset)
          \(bold)\u{2318}N\(reset)\(subdued)                  New workspace\(reset)
          \(bold)\u{2318}T\(reset)\(subdued)                  New tab\(reset)
          \(bold)\u{2318}P\(reset)\(subdued)                  \(String(localized: "menu.file.goToWorkspace", defaultValue: "Go to Workspace…"))\(reset)
          \(bold)\u{2318}B\(reset)\(subdued)                  \(String(localized: "shortcut.toggleLeftSidebar.label", defaultValue: "Toggle Left Sidebar"))\(reset)
          \(bold)\u{2318}\u{2325}B\(reset)\(subdued)                 \(String(localized: "shortcut.toggleRightSidebar.label", defaultValue: "Toggle Right Sidebar"))\(reset)
          \(bold)\u{2318}D\(reset)\(subdued)                  \(String(localized: "shortcut.splitRight.label", defaultValue: "Split Right"))\(reset)
          \(bold)\u{2318}\u{21E7}D\(reset)\(subdued)                 \(String(localized: "shortcut.splitDown.label", defaultValue: "Split Down"))\(reset)
          \(bold)\u{2318}\u{21E7}P\(reset)\(subdued)                 \(String(localized: "menu.file.commandPalette", defaultValue: "Command Palette…"))\(reset)
          \(bold)\u{2318}\u{21E7}R\(reset)\(subdued)                 \(String(localized: "shortcut.renameWorkspace.label", defaultValue: "Rename Workspace"))\(reset)
          \(bold)\u{2318}\u{21E7}L\(reset)\(subdued)                 New browser\(reset)
          \(bold)\u{2318}\u{21E7}U\(reset)\(subdued)                 \(String(localized: "shortcut.jumpToUnread.label", defaultValue: "Jump to Latest Unread"))\(reset)
          \(bold)\u{2325}\u{2318}U\(reset)\(subdued)                 \(String(localized: "shortcut.toggleUnread.label", defaultValue: "Toggle Unread"))\(reset)
        """

        print()
        print(logo)
        print()
        print(shortcuts)
        print()
        print("  \(bold)Docs\(reset)\(subdued)                https://cmux.com/docs\(reset)")
        print("  \(bold)Discord\(reset)\(subdued)             https://discord.gg/xsgFEVrWCZ\(reset)")
        print("  \(bold)GitHub\(reset)\(subdued)              https://github.com/manaflow-ai/cmux (please leave a star ⭐)\(reset)")
        print("  \(bold)Email\(reset)\(subdued)               founders@cmux.com\(reset)")
        print()
        print("  \(subdued)Run \(reset)\(bold)cmux --help\(reset)\(subdued) for all commands.\(reset)")
        print("  \(subdued)Run \(reset)\(bold)cmux shortcuts\(reset)\(subdued) to edit shortcuts.\(reset)")
        print("  \(subdued)Run \(reset)\(bold)cmux feedback\(reset)\(subdued) to report a bug.\(reset)")
        print()
    }

    func resolvedVersionInfo() -> [String: String] {
        var info: [String: String] = [:]
        if let main = versionInfo(from: Bundle.main.infoDictionary) {
            info.merge(main, uniquingKeysWith: { current, _ in current })
        }

        let needsPlistFallback =
            info["CFBundleShortVersionString"] == nil ||
            info["CFBundleVersion"] == nil ||
            info["CMUXCommit"] == nil
        if needsPlistFallback {
            for plistURL in candidateInfoPlistURLs() {
                guard let data = try? Data(contentsOf: plistURL),
                      let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                      let dictionary = raw as? [String: Any],
                      let parsed = versionInfo(from: dictionary)
                else {
                    continue
                }
                info.merge(parsed, uniquingKeysWith: { current, _ in current })
                if info["CFBundleShortVersionString"] != nil,
                   info["CFBundleVersion"] != nil,
                   info["CMUXCommit"] != nil {
                    break
                }
            }
        }

        let needsProjectFallback =
            info["CFBundleShortVersionString"] == nil ||
            info["CFBundleVersion"] == nil ||
            info["CMUXCommit"] == nil
        if needsProjectFallback, let fromProject = versionInfoFromProjectFile() {
            info.merge(fromProject, uniquingKeysWith: { current, _ in current })
        }

        if info["CMUXCommit"] == nil,
           let commit = normalizedCommitHash(ProcessInfo.processInfo.environment["CMUX_COMMIT"]) {
            info["CMUXCommit"] = commit
        }

        return info
    }

    private func versionInfo(from dictionary: [String: Any]?) -> [String: String]? {
        guard let dictionary else { return nil }

        var info: [String: String] = [:]
        if let version = dictionary["CFBundleShortVersionString"] as? String {
            let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                info["CFBundleShortVersionString"] = trimmed
            }
        }
        if let build = dictionary["CFBundleVersion"] as? String {
            let trimmed = build.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                info["CFBundleVersion"] = trimmed
            }
        }
        if let commit = dictionary["CMUXCommit"] as? String,
           let normalizedCommit = normalizedCommitHash(commit) {
            info["CMUXCommit"] = normalizedCommit
        }
        return info.isEmpty ? nil : info
    }

    private func versionInfoFromProjectFile() -> [String: String]? {
        guard let executableURL = resolvedExecutableURL() else {
            return nil
        }

        let fileManager = FileManager.default
        var current = executableURL.deletingLastPathComponent().standardizedFileURL

        while true {
            let projectFile = current.appendingPathComponent("cmux.xcodeproj/project.pbxproj")
            if fileManager.fileExists(atPath: projectFile.path),
               let contents = try? String(contentsOf: projectFile, encoding: .utf8) {
                var info: [String: String] = [:]
                if let version = firstProjectSetting("MARKETING_VERSION", in: contents) {
                    info["CFBundleShortVersionString"] = version
                }
                if let build = firstProjectSetting("CURRENT_PROJECT_VERSION", in: contents) {
                    info["CFBundleVersion"] = build
                }
                if let commit = gitCommitHash(at: current) {
                    info["CMUXCommit"] = commit
                }
                if !info.isEmpty {
                    return info
                }
            }

            guard let parent = parentSearchURL(for: current) else {
                break
            }
            current = parent
        }

        return nil
    }

    private func firstProjectSetting(_ key: String, in source: String) -> String? {
        let pattern = NSRegularExpression.escapedPattern(for: key) + "\\s*=\\s*([^;]+);"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let searchRange = NSRange(source.startIndex..<source.endIndex, in: source)
        guard let match = regex.firstMatch(in: source, options: [], range: searchRange),
              match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: source)
        else {
            return nil
        }
        let value = source[valueRange]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !value.isEmpty, !value.contains("$(") else {
            return nil
        }
        return value
    }

    private func gitCommitHash(at directory: URL) -> String? {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory.path, "rev-parse", "--short=9", "HEAD"]
        process.standardOutput = stdout
        process.standardError = Pipe()

        do {
            try cliRunProcess(process)
        } catch {
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return nil
        }

        let data = stdout.fileHandleForReading.readDataToEndOfFileOrEmpty()
        guard let output = String(data: data, encoding: .utf8) else {
            return nil
        }
        return normalizedCommitHash(output)
    }

    private func normalizedCommitHash(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else {
            return nil
        }
        let normalized = trimmed.lowercased()
        let allowed = CharacterSet(charactersIn: "0123456789abcdef")
        guard normalized.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return String(normalized.prefix(12))
    }

    // Foundation can walk past "/" into "/.." when repeatedly deleting path
    // components, so stop once the canonical root is reached.
    func parentSearchURL(for url: URL) -> URL? {
        let standardized = url.standardizedFileURL
        let path = standardized.path
        guard !path.isEmpty, path != "/" else {
            return nil
        }

        let parent = standardized.deletingLastPathComponent().standardizedFileURL
        guard parent.path != path else {
            return nil
        }
        return parent
    }

    private func candidateInfoPlistURLs() -> [URL] {
        guard let executableURL = resolvedExecutableURL() else {
            return []
        }

        let fileManager = FileManager.default

        var candidates: [URL] = []
        var seen: Set<String> = []
        func appendIfExisting(_ url: URL) {
            let path = url.path
            guard !path.isEmpty else { return }
            guard seen.insert(path).inserted else { return }
            guard fileManager.fileExists(atPath: path) else { return }
            candidates.append(url)
        }

        var current = executableURL.deletingLastPathComponent().standardizedFileURL
        while true {
            if current.pathExtension == "app" {
                appendIfExisting(current.appendingPathComponent("Contents/Info.plist"))
            }
            if current.lastPathComponent == "Contents" {
                appendIfExisting(current.appendingPathComponent("Info.plist"))
            }

            let projectMarker = current.appendingPathComponent("cmux.xcodeproj/project.pbxproj")
            let repoInfo = current.appendingPathComponent("Resources/Info.plist")
            if fileManager.fileExists(atPath: projectMarker.path),
               fileManager.fileExists(atPath: repoInfo.path) {
                appendIfExisting(repoInfo)
                break
            }

            guard let parent = parentSearchURL(for: current) else {
                break
            }
            current = parent
        }
        // If we already found an ancestor bundle or repo Info.plist, avoid scanning
        // sibling app bundles. Large Resources directories can otherwise balloon RSS.
        guard candidates.isEmpty else {
            return candidates
        }
        let searchRoots = [
            executableURL.deletingLastPathComponent().standardizedFileURL,
            executableURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
        ]
        for root in searchRoots {
            guard let entries = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
                errorHandler: { _, _ in true }
            ) else {
                continue
            }
            for case let entry as URL in entries where entry.pathExtension == "app" {
                appendIfExisting(entry.appendingPathComponent("Contents/Info.plist"))
            }
        }
        return candidates
    }
    private func currentExecutablePath() -> String? {
        if let path = CLIExecutableLocator.currentExecutableURL()?.path
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty {
            return path
        }
        return args.first
    }
    func resolvedExecutableURL() -> URL? {
        guard let executable = currentExecutablePath(), !executable.isEmpty else {
            return nil
        }
        let expanded = (executable as NSString).expandingTildeInPath
        if let resolvedPath = realpath(expanded, nil) {
            defer { free(resolvedPath) }
            return URL(fileURLWithPath: String(cString: resolvedPath)).standardizedFileURL
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }
}

enum CMUXCLIOutput {
    static func writeStandardError(_ message: String) {
        cliWriteStderr(message)
    }
}
/// The standard descriptors the caller left open when the CLI started.
enum CLIStandardDescriptors {
    /// Read once, on first access at the top of `main`.
    static let openAtLaunch: [Int32] = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO].filter {
        fcntl($0, F_GETFD) >= 0
    }
}

@main
struct CMUXTermMain {
    static func main() async {
        // Record the caller's standard descriptors before anything can open a
        // file that reuses a closed standard number.
        _ = CLIStandardDescriptors.openAtLaunch
        let initialSIGPIPEInspectionPayload = CMUXCLI.currentSIGPIPEInspectionPayload()
        _ = signal(SIGPIPE, SIG_DFL)
        configureCLIStdioNoSIGPIPE()

        if shouldUseFacade() {
            await CmuxCommand.runFacade()
            return
        }

        let cli = CMUXCLI(
            args: CommandLine.arguments,
            initialSIGPIPEInspectionPayload: initialSIGPIPEInspectionPayload
        )
        do {
            try await cli.run()
        } catch {
            if !cli.shouldSuppressSSHPTYAttachRetryError(error) {
                // Error text can carry strings from the app on the socket.
                CMUXCLIOutput.writeStandardError(
                    "Error: \(CLITerminalText.printable(String(describing: error), keepingLineBreaks: true))\n"
                )
            }
            let exitCode = (error as? CLIError)?.exitCode ?? 1
            exit(exitCode)
        }
    }

    /// ArgumentParser runs an invocation only when the first non-global argument
    /// names a command the facade implements itself (completion and the tree
    /// dump). Every other command, declared or not, stays on the hand-rolled
    /// parser: its declaration exists for completion and typo suggestions, and
    /// its `run()` would re-parse the raw argv anyway, so parsing it here first
    /// could only reject shapes the legacy runner accepts. A command family
    /// joins `facadeNativeCommandNames` when its runner moves into the facade.
    private static func shouldUseFacade() -> Bool {
        if ProcessInfo.processInfo.environment["CMUX_CLI_LEGACY_PARSER"] == "1" {
            return false
        }
        // A shell's generated completion script invokes the binary as
        // `cmux ---completion <command path...> -- <argument> <partial>` to
        // resolve a `.custom` completion handler. That marker is always the
        // literal first argument, is not a declared command name, and must
        // always reach ArgumentParser or every dynamic completion silently
        // breaks in real shell usage.
        if CommandLine.arguments.dropFirst().first == "---completion" {
            return true
        }
        guard let command = firstNonGlobalArgument(CommandLine.arguments.dropFirst()) else {
            return false
        }
        return CmuxCommand.facadeNativeCommandNames.contains(command)
    }

    private static func firstNonGlobalArgument(_ arguments: ArraySlice<String>) -> String? {
        let optionsWithValues = CMUXCLI.valueTakingGlobalOptionNames
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index = arguments.index(after: index)
            if argument == "--" {
                // Everything after a bare `--` is payload, not a global option
                // or a command name, so there is nothing left to route on.
                return nil
            }
            if argument == "--json" {
                continue
            }
            // An empty inline value (`--socket=`) is malformed; leave it as the
            // routing token so the legacy path rejects it like `CMUXCLI.run()`.
            if let inlineValue = CMUXCLI.splitGlobalOption(argument).inlineValue, !inlineValue.isEmpty {
                continue
            }
            if optionsWithValues.contains(argument) {
                guard index < arguments.endIndex else { return nil }
                index = arguments.index(after: index)
                continue
            }
            return argument
        }
        return nil
    }
}
