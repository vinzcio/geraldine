import Foundation

public enum ControlProtocol {
    /// Bumped only for a breaking wire-format change.
    public static let version = 1
    /// Bumped only for a breaking response-schema change.
    public static let schemaVersion = 1
}

public enum ControlErrorCode: String, Codable, Sendable {
    case usage, failed, notRunning, permission, unsupported, invalidValue
}

public struct ControlErrorPayload: Codable, Equatable, Sendable {
    public var code: ControlErrorCode
    public var message: String
    public var hint: String?

    public init(code: ControlErrorCode, message: String, hint: String? = nil) {
        self.code = code; self.message = message; self.hint = hint
    }

    /// Exit status mapping shared by the CLI and its tests.
    public var exitCode: Int32 {
        switch code {
        case .usage, .invalidValue: 2
        case .notRunning, .unsupported: 3
        case .permission: 4
        case .failed: 1
        }
    }
}

public struct ControlRequest: Codable, Sendable {
    public var protocolVersion: Int
    public var id: String
    public var command: String
    public var arguments: [String]
    public var options: [String: String]
    /// Additive wire field: `true` requests socket reuse; absent keeps one-shot close.
    public var keepAlive: Bool?

    public init(
        id: String = UUID().uuidString, command: String, arguments: [String] = [],
        options: [String: String] = [:], protocolVersion: Int = ControlProtocol.version, keepAlive: Bool? = nil
    ) {
        self.protocolVersion = protocolVersion; self.id = id; self.command = command
        self.arguments = arguments; self.options = options; self.keepAlive = keepAlive
    }
}

public struct ControlResponse: Codable, Sendable {
    public var protocolVersion: Int
    public var schemaVersion: Int
    public var id: String
    public var command: String
    public var ok: Bool
    public var text: [String]?
    public var result: JSONValue?
    public var warnings: [String]
    public var error: ControlErrorPayload?
    /// Echoed only by a server that honored a keep-alive request.
    public var keepAlive: Bool?

    public init(
        protocolVersion: Int = ControlProtocol.version, schemaVersion: Int = ControlProtocol.schemaVersion,
        id: String = UUID().uuidString, command: String, ok: Bool, text: [String]? = nil,
        result: JSONValue? = nil, warnings: [String] = [], error: ControlErrorPayload? = nil
    ) {
        self.protocolVersion = protocolVersion; self.schemaVersion = schemaVersion; self.id = id
        self.command = command; self.ok = ok; self.text = text; self.result = result
        self.warnings = warnings; self.error = error
    }

    public static func success(
        for request: ControlRequest, text: [String]? = nil, result: JSONValue? = nil, warnings: [String] = []
    ) -> ControlResponse {
        ControlResponse(id: request.id, command: request.command, ok: true, text: text, result: result, warnings: warnings)
    }

    public static func failure(
        for request: ControlRequest, code: ControlErrorCode, message: String, hint: String? = nil, text: [String]? = nil
    ) -> ControlResponse {
        ControlResponse(id: request.id, command: request.command, ok: false, text: text,
                        error: ControlErrorPayload(code: code, message: message, hint: hint))
    }

    /// CLI-side failures use the same envelope as server failures.
    public static func localFailure(
        id: String = UUID().uuidString, command: String, code: ControlErrorCode, message: String, hint: String? = nil
    ) -> ControlResponse {
        ControlResponse(id: id, command: command, ok: false, error: ControlErrorPayload(code: code, message: message, hint: hint))
    }

    public static func usageFailure(id: String = UUID().uuidString, command: String, message: String?) -> ControlResponse {
        let usage = CommandCatalog.command(named: command).map { "usage: \($0.usage)" }
        return ControlResponse(id: id, command: command, ok: false, text: usage.map { [$0] },
                               error: ControlErrorPayload(code: .usage, message: message ?? "Invalid command arguments.", hint: usage))
    }

    public func encodedLine(pretty: Bool = false) -> String {
        String(decoding: encodedOutput(pretty: pretty).data, as: UTF8.self)
    }

    /// Preserves correlation and envelope even when a non-finite value fails JSON encoding.
    func encodedOutput(pretty: Bool = false) -> (response: ControlResponse, data: Data) {
        guard let data = try? (pretty ? ControlCoding.pretty : ControlCoding.compact).encode(self) else {
            return ControlResponse.localFailure(id: id, command: command, code: .failed,
                                                message: "Could not encode the response.").encodedOutput(pretty: pretty)
        }
        return (self, data)
    }

    public var exitCode: Int32 { ok ? 0 : error?.exitCode ?? 1 }
}

public struct DoctorCheck: Codable, Equatable, Sendable {
    public var name: String
    public var status: String
    public var detail: String

    public init(name: String, status: String, detail: String) {
        self.name = name; self.status = status; self.detail = detail
    }

    public var json: JSONValue { .object(["name": .string(name), "status": .string(status), "detail": .string(detail)]) }
    public var line: String { "[\(status.uppercased())] \(name): \(detail)" }

    /// Shared socket-file check: an owned socket with mode 0600, or nil when absent.
    public static func socketFile(at path: String) -> (owned: Bool, mode: Int)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let owner = (attributes[.ownerAccountID] as? NSNumber)?.intValue
        return (attributes[.type] as? FileAttributeType == .typeSocket && owner == Int(geteuid()) && mode == 0o600, mode)
    }
}
