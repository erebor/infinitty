import Foundation

public enum InfinittyCommandDomain: String, Codable, CaseIterable, Sendable {
    case inspect
    case layout
    case terminal
    case browser
    case chat
    case channel
    case workspace
    case surface
    case presence
    case system
    case batch
}

public enum InfinittyJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([InfinittyJSONValue])
    case object([String: InfinittyJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([InfinittyJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: InfinittyJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .integer(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

public struct InfinittyCommandPreconditions: Codable, Equatable, Sendable {
    public var instanceId: String?
    public var stateRevision: UInt64?
    public var focusedPaneId: String?
    public var currentURL: String?
    public var resourceRevisions: [String: UInt64]?

    public init(
        instanceId: String? = nil,
        stateRevision: UInt64? = nil,
        focusedPaneId: String? = nil,
        currentURL: String? = nil,
        resourceRevisions: [String: UInt64]? = nil
    ) {
        self.instanceId = instanceId
        self.stateRevision = stateRevision
        self.focusedPaneId = focusedPaneId
        self.currentURL = currentURL
        self.resourceRevisions = resourceRevisions
    }
}

public enum InfinittyCommandFailureMode: String, Codable, Sendable {
    case stop
    case `continue`
}

public struct InfinittyCommandExecution: Codable, Equatable, Sendable {
    public var failureMode: InfinittyCommandFailureMode
    public var dryRun: Bool
    public var timeoutMilliseconds: Int?

    public init(
        failureMode: InfinittyCommandFailureMode = .stop,
        dryRun: Bool = false,
        timeoutMilliseconds: Int? = nil
    ) {
        self.failureMode = failureMode
        self.dryRun = dryRun
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case failureMode, dryRun, timeoutMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        failureMode = try container.decodeIfPresent(
            InfinittyCommandFailureMode.self, forKey: .failureMode) ?? .stop
        dryRun = try container.decodeIfPresent(Bool.self, forKey: .dryRun) ?? false
        timeoutMilliseconds = try container.decodeIfPresent(
            Int.self, forKey: .timeoutMilliseconds)
    }
}

public struct InfinittyCommandAction: Codable, Equatable, Sendable {
    public var id: String
    public var op: String
    public var arguments: [String: InfinittyJSONValue]

    public init(
        id: String,
        op: String,
        arguments: [String: InfinittyJSONValue] = [:]
    ) {
        self.id = id
        self.op = op
        self.arguments = arguments
    }

    private enum CodingKeys: String, CodingKey {
        case id, op, arguments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        op = try container.decode(String.self, forKey: .op)
        arguments = try container.decodeIfPresent(
            [String: InfinittyJSONValue].self, forKey: .arguments) ?? [:]
    }
}

public struct InfinittyCommandRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var domain: InfinittyCommandDomain
    public var requestId: String
    public var idempotencyKey: String?
    public var preconditions: InfinittyCommandPreconditions?
    public var execution: InfinittyCommandExecution?
    public var actions: [InfinittyCommandAction]

    public init(
        version: Int = Self.currentVersion,
        domain: InfinittyCommandDomain,
        requestId: String = UUID().uuidString.lowercased(),
        idempotencyKey: String? = nil,
        preconditions: InfinittyCommandPreconditions? = nil,
        execution: InfinittyCommandExecution? = nil,
        actions: [InfinittyCommandAction]
    ) {
        self.version = version
        self.domain = domain
        self.requestId = requestId
        self.idempotencyKey = idempotencyKey
        self.preconditions = preconditions
        self.execution = execution
        self.actions = actions
    }

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case domain, requestId, idempotencyKey, preconditions, execution, actions
    }
}

public enum InfinittyCommandActionStatus: String, Codable, Sendable {
    case succeeded
    case failed
    case skipped
    case cancelled
}

public struct InfinittyCommandResource: Codable, Equatable, Sendable {
    public var kind: String
    public var id: String
    public var revision: UInt64?

    public init(kind: String, id: String, revision: UInt64? = nil) {
        self.kind = kind
        self.id = id
        self.revision = revision
    }
}

public enum InfinittyCommandErrorCategory: String, Codable, Sendable {
    case validation
    case permission
    case conflict
    case notFound = "not_found"
    case timeout
    case cancelled
    case unavailable
    case internalError = "internal"
}

public struct InfinittyCommandError: Codable, Equatable, Sendable, Error {
    public var code: String
    public var category: InfinittyCommandErrorCategory
    public var message: String
    public var retryable: Bool
    public var target: String?
    public var field: String?
    public var remediation: String?
    public var details: [String: InfinittyJSONValue]?

    public init(
        code: String,
        category: InfinittyCommandErrorCategory,
        message: String,
        retryable: Bool = false,
        target: String? = nil,
        field: String? = nil,
        remediation: String? = nil,
        details: [String: InfinittyJSONValue]? = nil
    ) {
        self.code = code
        self.category = category
        self.message = message
        self.retryable = retryable
        self.target = target
        self.field = field
        self.remediation = remediation
        self.details = details
    }
}

public struct InfinittyCommandActionResult: Codable, Equatable, Sendable {
    public var id: String
    public var status: InfinittyCommandActionStatus
    public var resource: InfinittyCommandResource?
    public var data: InfinittyJSONValue?
    public var error: InfinittyCommandError?

    public init(
        id: String,
        status: InfinittyCommandActionStatus,
        resource: InfinittyCommandResource? = nil,
        data: InfinittyJSONValue? = nil,
        error: InfinittyCommandError? = nil
    ) {
        self.id = id
        self.status = status
        self.resource = resource
        self.data = data
        self.error = error
    }
}

public struct InfinittyCommandWarning: Codable, Equatable, Sendable {
    public var code: String
    public var message: String
    public var actionId: String?

    public init(code: String, message: String, actionId: String? = nil) {
        self.code = code
        self.message = message
        self.actionId = actionId
    }
}

public struct InfinittyCommandResponse: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var ok: Bool
    public var requestId: String
    public var revision: UInt64?
    public var replayed: Bool
    public var partial: Bool
    public var results: [InfinittyCommandActionResult]
    public var warnings: [InfinittyCommandWarning]
    public var error: InfinittyCommandError?

    public init(
        version: Int = Self.currentVersion,
        ok: Bool,
        requestId: String,
        revision: UInt64? = nil,
        replayed: Bool = false,
        partial: Bool = false,
        results: [InfinittyCommandActionResult] = [],
        warnings: [InfinittyCommandWarning] = [],
        error: InfinittyCommandError? = nil
    ) {
        self.version = version
        self.ok = ok
        self.requestId = requestId
        self.revision = revision
        self.replayed = replayed
        self.partial = partial
        self.results = results
        self.warnings = warnings
        self.error = error
    }

    public static func success(
        requestId: String,
        revision: UInt64? = nil,
        replayed: Bool = false,
        partial: Bool = false,
        results: [InfinittyCommandActionResult],
        warnings: [InfinittyCommandWarning] = []
    ) -> Self {
        Self(
            ok: true, requestId: requestId, revision: revision,
            replayed: replayed, partial: partial, results: results,
            warnings: warnings)
    }

    public static func failure(
        requestId: String,
        error: InfinittyCommandError,
        revision: UInt64? = nil,
        replayed: Bool = false,
        partial: Bool = false,
        results: [InfinittyCommandActionResult] = [],
        warnings: [InfinittyCommandWarning] = []
    ) -> Self {
        Self(
            ok: false, requestId: requestId, revision: revision,
            replayed: replayed, partial: partial, results: results,
            warnings: warnings, error: error)
    }

    private enum CodingKeys: String, CodingKey {
        case version = "v"
        case ok, requestId, revision, replayed, partial, results, warnings, error
    }
}
