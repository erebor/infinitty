import Foundation

public enum InfinittyCommandLimits {
    public static let maximumActions = 32
    public static let maximumRequestBytes = 64 * 1024
    public static let maximumResponseBytes = 1024 * 1024
    public static let maximumIdentifierBytes = 128
    public static let maximumIdempotencyKeyBytes = 256
    public static let maximumArgumentStringBytes = 32 * 1024
    public static let maximumResultStringBytes = 512 * 1024
    public static let maximumCollectionEntries = 256
    public static let maximumJSONDepth = 12
    public static let maximumPreconditionRevisions = 64
    public static let maximumWarnings = 64
    public static let maximumTimeoutMilliseconds = 120_000
}

public enum InfinittyCommandValidationError: Error, Equatable, LocalizedError {
    case unsupportedVersion(Int)
    case invalidRequestId
    case invalidIdempotencyKey
    case idempotencyKeyRequired
    case emptyActions
    case tooManyActions(Int)
    case duplicateActionId(String)
    case invalidActionId(String)
    case unknownOperation(String)
    case operationDomainMismatch(operation: String, expected: InfinittyCommandDomain)
    case invalidTimeout(Int)
    case invalidPrecondition(String)
    case argumentLimitExceeded(actionId: String, reason: String)
    case requestTooLarge(Int)
    case invalidResponse(String)
    case responseTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "Unsupported command version \(version)."
        case .invalidRequestId:
            return "requestId must be a bounded identifier."
        case .invalidIdempotencyKey:
            return "idempotencyKey must be non-empty and at most 256 UTF-8 bytes."
        case .idempotencyKeyRequired:
            return "Mutating requests require an idempotencyKey."
        case .emptyActions:
            return "At least one action is required."
        case .tooManyActions(let count):
            return "The request has \(count) actions; the maximum is 32."
        case .duplicateActionId(let id):
            return "Action id '\(id)' is duplicated."
        case .invalidActionId(let id):
            return "Action id '\(id)' is invalid."
        case .unknownOperation(let operation):
            return "Unknown operation '\(operation)'."
        case .operationDomainMismatch(let operation, let expected):
            return "Operation '\(operation)' does not belong to the \(expected.rawValue) domain."
        case .invalidTimeout(let value):
            return "timeoutMilliseconds \(value) is outside the supported range."
        case .invalidPrecondition(let field):
            return "Precondition '\(field)' is invalid or too large."
        case .argumentLimitExceeded(let id, let reason):
            return "Arguments for action '\(id)' exceed a limit: \(reason)."
        case .requestTooLarge(let size):
            return "Encoded request is \(size) bytes; the maximum is 65536."
        case .invalidResponse(let reason):
            return "Invalid command response: \(reason)."
        case .responseTooLarge(let size):
            return "Encoded response is \(size) bytes; the maximum is 1048576."
        }
    }
}

public enum InfinittyCommandValidator {
    public static func validate(_ request: InfinittyCommandRequest) throws {
        guard request.version == InfinittyCommandRequest.currentVersion else {
            throw InfinittyCommandValidationError.unsupportedVersion(request.version)
        }
        guard validIdentifier(request.requestId) else {
            throw InfinittyCommandValidationError.invalidRequestId
        }
        if let key = request.idempotencyKey,
           key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || key.utf8.count > InfinittyCommandLimits.maximumIdempotencyKeyBytes {
            throw InfinittyCommandValidationError.invalidIdempotencyKey
        }
        guard !request.actions.isEmpty else {
            throw InfinittyCommandValidationError.emptyActions
        }
        guard request.actions.count <= InfinittyCommandLimits.maximumActions else {
            throw InfinittyCommandValidationError.tooManyActions(request.actions.count)
        }
        if let timeout = request.execution?.timeoutMilliseconds,
           timeout < 1 || timeout > InfinittyCommandLimits.maximumTimeoutMilliseconds {
            throw InfinittyCommandValidationError.invalidTimeout(timeout)
        }
        try validate(request.preconditions)

        var ids = Set<String>()
        var effects: [InfinittyCommandEffectMetadata] = []
        for action in request.actions {
            guard validIdentifier(action.id) else {
                throw InfinittyCommandValidationError.invalidActionId(action.id)
            }
            guard ids.insert(action.id).inserted else {
                throw InfinittyCommandValidationError.duplicateActionId(action.id)
            }
            guard let operation = InfinittyCommandOperationCatalog.operation(named: action.op) else {
                throw InfinittyCommandValidationError.unknownOperation(action.op)
            }
            if request.domain != .batch, operation.domain != request.domain {
                throw InfinittyCommandValidationError.operationDomainMismatch(
                    operation: action.op, expected: request.domain)
            }
            effects.append(operation.effects)
            do {
                try validateJSON(
                    .object(action.arguments), depth: 0,
                    maximumStringBytes: InfinittyCommandLimits.maximumArgumentStringBytes)
            } catch let error as JSONLimitError {
                throw InfinittyCommandValidationError.argumentLimitExceeded(
                    actionId: action.id, reason: error.description)
            }
        }

        let combinedEffects = InfinittyCommandEffectMetadata.combined(effects)
        if !combinedEffects.readOnly,
           request.execution?.dryRun != true,
           request.idempotencyKey == nil {
            throw InfinittyCommandValidationError.idempotencyKeyRequired
        }

        let encoded = try canonicalEncoder().encode(request)
        guard encoded.count <= InfinittyCommandLimits.maximumRequestBytes else {
            throw InfinittyCommandValidationError.requestTooLarge(encoded.count)
        }
    }

    public static func validate(_ response: InfinittyCommandResponse) throws {
        guard response.version == InfinittyCommandResponse.currentVersion else {
            throw InfinittyCommandValidationError.unsupportedVersion(response.version)
        }
        guard validIdentifier(response.requestId) else {
            throw InfinittyCommandValidationError.invalidResponse("invalid requestId")
        }
        guard response.results.count <= InfinittyCommandLimits.maximumActions else {
            throw InfinittyCommandValidationError.invalidResponse("too many action results")
        }
        guard response.warnings.count <= InfinittyCommandLimits.maximumWarnings else {
            throw InfinittyCommandValidationError.invalidResponse("too many warnings")
        }
        guard response.ok == (response.error == nil) else {
            throw InfinittyCommandValidationError.invalidResponse(
                response.ok ? "successful response contains an error" : "failed response has no error")
        }
        var ids = Set<String>()
        for result in response.results {
            guard validIdentifier(result.id), ids.insert(result.id).inserted else {
                throw InfinittyCommandValidationError.invalidResponse(
                    "invalid or duplicate result id '\(result.id)'")
            }
            if result.status == .failed, result.error == nil {
                throw InfinittyCommandValidationError.invalidResponse(
                    "failed result '\(result.id)' has no error")
            }
            if let data = result.data {
                do {
                    try validateJSON(
                        data, depth: 0,
                        maximumStringBytes: InfinittyCommandLimits.maximumResultStringBytes)
                } catch let error as JSONLimitError {
                    throw InfinittyCommandValidationError.invalidResponse(error.description)
                }
            }
        }
        let encoded = try canonicalEncoder().encode(response)
        guard encoded.count <= InfinittyCommandLimits.maximumResponseBytes else {
            throw InfinittyCommandValidationError.responseTooLarge(encoded.count)
        }
    }

    private static func validate(_ value: InfinittyCommandPreconditions?) throws {
        guard let value else { return }
        for (field, text, limit) in [
            ("instanceId", value.instanceId, InfinittyCommandLimits.maximumIdentifierBytes),
            ("focusedPaneId", value.focusedPaneId, InfinittyCommandLimits.maximumIdentifierBytes),
            ("currentURL", value.currentURL, 4_096),
        ] {
            if let text,
               text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || text.utf8.count > limit {
                throw InfinittyCommandValidationError.invalidPrecondition(field)
            }
        }
        if let revisions = value.resourceRevisions {
            guard revisions.count <= InfinittyCommandLimits.maximumPreconditionRevisions else {
                throw InfinittyCommandValidationError.invalidPrecondition("resourceRevisions")
            }
            for key in revisions.keys where !validIdentifier(key, maximumBytes: 256) {
                throw InfinittyCommandValidationError.invalidPrecondition("resourceRevisions")
            }
        }
    }

    private static func validIdentifier(
        _ value: String,
        maximumBytes: Int = InfinittyCommandLimits.maximumIdentifierBytes
    ) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maximumBytes else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 45, 46, 48...57, 58, 65...90, 95, 97...122:
                return true
            default:
                return false
            }
        }
    }

    private enum JSONLimitError: Error, CustomStringConvertible {
        case depth
        case collection(Int)
        case string(actual: Int, limit: Int)
        case nonFiniteNumber

        var description: String {
            switch self {
            case .depth: return "JSON nesting exceeds 12 levels"
            case .collection(let count): return "a collection has \(count) entries; maximum is 256"
            case .string(let actual, let limit):
                return "a string has \(actual) UTF-8 bytes; maximum is \(limit)"
            case .nonFiniteNumber: return "numbers must be finite"
            }
        }
    }

    private static func validateJSON(
        _ value: InfinittyJSONValue,
        depth: Int,
        maximumStringBytes: Int
    ) throws {
        guard depth <= InfinittyCommandLimits.maximumJSONDepth else {
            throw JSONLimitError.depth
        }
        switch value {
        case .null, .bool, .integer:
            return
        case .number(let number):
            guard number.isFinite else { throw JSONLimitError.nonFiniteNumber }
        case .string(let string):
            guard string.utf8.count <= maximumStringBytes else {
                throw JSONLimitError.string(
                    actual: string.utf8.count, limit: maximumStringBytes)
            }
        case .array(let values):
            guard values.count <= InfinittyCommandLimits.maximumCollectionEntries else {
                throw JSONLimitError.collection(values.count)
            }
            for value in values {
                try validateJSON(
                    value, depth: depth + 1,
                    maximumStringBytes: maximumStringBytes)
            }
        case .object(let values):
            guard values.count <= InfinittyCommandLimits.maximumCollectionEntries else {
                throw JSONLimitError.collection(values.count)
            }
            for (key, value) in values {
                guard key.utf8.count <= InfinittyCommandLimits.maximumIdentifierBytes else {
                    throw JSONLimitError.string(
                        actual: key.utf8.count,
                        limit: InfinittyCommandLimits.maximumIdentifierBytes)
                }
                try validateJSON(
                    value, depth: depth + 1,
                    maximumStringBytes: maximumStringBytes)
            }
        }
    }

    fileprivate static func canonicalEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public enum InfinittyCommandCodecError: Error, Equatable, LocalizedError {
    case payloadTooLarge(actual: Int, limit: Int)
    case malformedBase64URL
    case invalidJSON(String)
    case validation(InfinittyCommandValidationError)

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge(let actual, let limit):
            return "Payload is \(actual) bytes; the maximum is \(limit)."
        case .malformedBase64URL:
            return "Payload must be base64url-encoded JSON."
        case .invalidJSON(let message):
            return "Invalid command JSON: \(message)"
        case .validation(let error):
            return error.localizedDescription
        }
    }
}

public enum InfinittyCommandCodec {
    public static func encodeRequest(_ request: InfinittyCommandRequest) throws -> Data {
        do {
            try InfinittyCommandValidator.validate(request)
            return try InfinittyCommandValidator.canonicalEncoder().encode(request)
        } catch let error as InfinittyCommandValidationError {
            throw InfinittyCommandCodecError.validation(error)
        } catch {
            throw InfinittyCommandCodecError.invalidJSON(error.localizedDescription)
        }
    }

    public static func decodeRequest(_ data: Data) throws -> InfinittyCommandRequest {
        guard data.count <= InfinittyCommandLimits.maximumRequestBytes else {
            throw InfinittyCommandCodecError.payloadTooLarge(
                actual: data.count, limit: InfinittyCommandLimits.maximumRequestBytes)
        }
        do {
            let request = try JSONDecoder().decode(InfinittyCommandRequest.self, from: data)
            try InfinittyCommandValidator.validate(request)
            return request
        } catch let error as InfinittyCommandValidationError {
            throw InfinittyCommandCodecError.validation(error)
        } catch {
            throw InfinittyCommandCodecError.invalidJSON(error.localizedDescription)
        }
    }

    public static func encodeResponse(_ response: InfinittyCommandResponse) throws -> Data {
        do {
            try InfinittyCommandValidator.validate(response)
            return try InfinittyCommandValidator.canonicalEncoder().encode(response)
        } catch let error as InfinittyCommandValidationError {
            throw InfinittyCommandCodecError.validation(error)
        } catch {
            throw InfinittyCommandCodecError.invalidJSON(error.localizedDescription)
        }
    }

    public static func decodeResponse(_ data: Data) throws -> InfinittyCommandResponse {
        guard data.count <= InfinittyCommandLimits.maximumResponseBytes else {
            throw InfinittyCommandCodecError.payloadTooLarge(
                actual: data.count, limit: InfinittyCommandLimits.maximumResponseBytes)
        }
        do {
            let response = try JSONDecoder().decode(InfinittyCommandResponse.self, from: data)
            try InfinittyCommandValidator.validate(response)
            return response
        } catch let error as InfinittyCommandValidationError {
            throw InfinittyCommandCodecError.validation(error)
        } catch {
            throw InfinittyCommandCodecError.invalidJSON(error.localizedDescription)
        }
    }

    public static func encodeRequestBase64URL(
        _ request: InfinittyCommandRequest
    ) throws -> String {
        base64URL(try encodeRequest(request))
    }

    public static func decodeRequestBase64URL(
        _ value: String
    ) throws -> InfinittyCommandRequest {
        try decodeRequest(try decodeBase64URL(value, limit: InfinittyCommandLimits.maximumRequestBytes))
    }

    public static func encodeResponseBase64URL(
        _ response: InfinittyCommandResponse
    ) throws -> String {
        base64URL(try encodeResponse(response))
    }

    public static func decodeResponseBase64URL(
        _ value: String
    ) throws -> InfinittyCommandResponse {
        try decodeResponse(try decodeBase64URL(value, limit: InfinittyCommandLimits.maximumResponseBytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ value: String, limit: Int) throws -> Data {
        let maximumEncodedBytes = ((limit + 2) / 3) * 4 + 4
        guard value.utf8.count <= maximumEncodedBytes else {
            throw InfinittyCommandCodecError.payloadTooLarge(
                actual: value.utf8.count, limit: maximumEncodedBytes)
        }
        guard value.unicodeScalars.allSatisfy({ scalar in
            switch scalar.value {
            case 45, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }) else {
            throw InfinittyCommandCodecError.malformedBase64URL
        }
        var base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), data.count <= limit else {
            throw InfinittyCommandCodecError.malformedBase64URL
        }
        return data
    }
}
