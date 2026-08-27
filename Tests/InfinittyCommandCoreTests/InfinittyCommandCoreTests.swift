import XCTest
@testable import InfinittyCommandCore

final class InfinittyCommandCoreTests: XCTestCase {
    func testRequestJSONAndBase64URLRoundTripPreservesCanonicalAlgebra() throws {
        let request = InfinittyCommandRequest(
            domain: .batch,
            requestId: "request-1",
            idempotencyKey: "review-workspace",
            preconditions: InfinittyCommandPreconditions(
                instanceId: "instance-1",
                stateRevision: 42,
                focusedPaneId: "pane-7",
                currentURL: "https://example.com/a/b",
                resourceRevisions: ["pane-7": 9]),
            execution: InfinittyCommandExecution(
                failureMode: .continue, timeoutMilliseconds: 30_000),
            actions: [
                InfinittyCommandAction(id: "observe", op: "pane.list"),
                InfinittyCommandAction(
                    id: "run", op: "terminal.run",
                    arguments: [
                        "command": .string("printf 'hello\\n'"),
                        "flags": .array([.bool(true), .null, .integer(3), .number(2.5)]),
                        "environment": .object(["LANG": .string("en_GB.UTF-8")]),
                    ]),
            ])

        let json = try InfinittyCommandCodec.encodeRequest(request)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["v"] as? Int, 1)
        XCTAssertNil(object["version"])
        XCTAssertEqual(try InfinittyCommandCodec.decodeRequest(json), request)

        let base64URL = try InfinittyCommandCodec.encodeRequestBase64URL(request)
        XCTAssertFalse(base64URL.contains("+"))
        XCTAssertFalse(base64URL.contains("/"))
        XCTAssertFalse(base64URL.contains("="))
        XCTAssertEqual(
            try InfinittyCommandCodec.decodeRequestBase64URL(base64URL), request)
    }

    func testSuccessAndFailureResponsesRoundTripWithStructuredFields() throws {
        let warning = InfinittyCommandWarning(
            code: "OUTPUT_TRUNCATED", message: "Only recent output was returned",
            actionId: "run")
        let success = InfinittyCommandResponse.success(
            requestId: "request-2", revision: 18, replayed: true, partial: true,
            results: [
                InfinittyCommandActionResult(
                    id: "run", status: .succeeded,
                    resource: InfinittyCommandResource(
                        kind: "terminal", id: "pane-2", revision: 4),
                    data: .object([
                        "exitCode": .integer(0), "output": .string("done"),
                    ])),
            ],
            warnings: [warning])
        XCTAssertEqual(
            try InfinittyCommandCodec.decodeResponse(
                InfinittyCommandCodec.encodeResponse(success)),
            success)

        let failureError = InfinittyCommandError(
            code: "STALE_REVISION", category: .conflict,
            message: "Pane state changed", retryable: true,
            target: "pane-2", field: "stateRevision",
            remediation: "Inspect the current state and retry.",
            details: ["actualRevision": .integer(19)])
        let failure = InfinittyCommandResponse.failure(
            requestId: "request-3", error: failureError, revision: 19,
            partial: true,
            results: [
                InfinittyCommandActionResult(
                    id: "focus", status: .failed, error: failureError),
            ])
        XCTAssertEqual(
            try InfinittyCommandCodec.decodeResponseBase64URL(
                InfinittyCommandCodec.encodeResponseBase64URL(failure)),
            failure)
    }

    func testOperationCatalogCoversEveryDomainAndProvidesConservativeAnnotations() {
        let names = InfinittyCommandOperationCatalog.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
        for domain in InfinittyCommandDomain.allCases where domain != .batch {
            XCTAssertFalse(
                InfinittyCommandOperationCatalog.operations(in: domain).isEmpty,
                "Missing operations for \(domain.rawValue)")
        }

        let inspect = InfinittyCommandOperationCatalog.effects(for: .inspect)
        XCTAssertEqual(
            inspect.mcpAnnotations,
            InfinittyMCPToolAnnotations(
                readOnlyHint: true, destructiveHint: false,
                idempotentHint: true, openWorldHint: false))

        let terminal = InfinittyCommandOperationCatalog.effects(for: .terminal)
        XCTAssertFalse(terminal.readOnly)
        XCTAssertTrue(terminal.destructive)
        XCTAssertFalse(terminal.idempotent)
        XCTAssertTrue(terminal.openWorld)
        XCTAssertTrue(terminal.requiresApproval)
        XCTAssertEqual(terminal.capabilities, ["terminal.execute"])

        let batch = InfinittyCommandOperationCatalog.effects(for: .batch)
        XCTAssertFalse(batch.readOnly)
        XCTAssertTrue(batch.destructive)
        XCTAssertFalse(batch.idempotent)
        XCTAssertTrue(batch.openWorld)
        XCTAssertTrue(batch.requiresApproval)
    }

    func testEveryOperationHasOneSelfDescribingArgumentGuide() throws {
        let operations = InfinittyCommandOperationCatalog.all.map(\.name)
        let guides = InfinittyCommandOperationGuideCatalog.all
        XCTAssertEqual(Set(guides.map(\.operation)), Set(operations))
        XCTAssertEqual(guides.count, operations.count)

        for guide in guides {
            XCTAssertFalse(guide.summary.isEmpty, guide.operation)
            XCTAssertTrue(
                guide.compactDescription.contains(guide.operation),
                guide.operation)
            let arguments = guide.requiredArguments + guide.optionalArguments
            XCTAssertEqual(
                Set(arguments.map(\.name)).count, arguments.count,
                "duplicate argument in \(guide.operation)")
            for argument in arguments {
                XCTAssertFalse(argument.summary.isEmpty, guide.operation)
                XCTAssertFalse(argument.constraint.isEmpty, guide.operation)
            }
            guard case .object(let schema) = guide.argumentsJSONSchema,
                  schema["type"] == .string("object"),
                  case .some(.object(let properties)) = schema["properties"] else {
                return XCTFail("invalid argument schema for \(guide.operation)")
            }
            XCTAssertEqual(Set(properties.keys), Set(arguments.map(\.name)))
            let required: Set<String>
            if case .some(.array(let values)) = schema["required"] {
                required = Set(values.compactMap {
                    guard case .string(let value) = $0 else { return nil }
                    return value
                })
            } else {
                required = []
            }
            XCTAssertEqual(required, Set(guide.requiredArguments.map(\.name)))
        }
    }

    func testChatTodoOperationsAreCanonicalAndAtomic() throws {
        let names = Set(InfinittyCommandOperationCatalog.operations(in: .chat).map(\.name))
        XCTAssertTrue(names.isSuperset(of: [
            "chat.todos_get", "chat.todos_set", "chat.todo_update",
        ]))
        let update = try XCTUnwrap(
            InfinittyCommandOperationGuideCatalog.guide(for: "chat.todo_update"))
        XCTAssertEqual(update.requiredArguments.map(\.name), ["status"])
        XCTAssertTrue(update.optionalArguments.map(\.name).contains("all"))
        XCTAssertFalse(update.requiredArguments.map(\.name).contains("chatId"))
    }

    func testAccessibilityAuditIsAFirstClassReadOnlySystemOperation() throws {
        let operation = try XCTUnwrap(
            InfinittyCommandOperationCatalog.operation(
                named: "system.accessibility_audit"))
        XCTAssertEqual(operation.domain, .system)
        XCTAssertTrue(operation.effects.readOnly)
        XCTAssertTrue(operation.effects.idempotent)
        XCTAssertFalse(operation.effects.destructive)
        XCTAssertFalse(operation.effects.openWorld)
        XCTAssertFalse(operation.effects.requiresApproval)

        let guide = try XCTUnwrap(
            InfinittyCommandOperationGuideCatalog.guide(
                for: "system.accessibility_audit"))
        XCTAssertTrue(guide.requiredArguments.isEmpty)
        XCTAssertTrue(guide.optionalArguments.isEmpty)
        XCTAssertTrue(guide.summary.contains("Voice"))
        XCTAssertTrue(guide.summary.contains("Chat"))
    }

    func testParkedAgentProgressIsAFirstClassPresenceContract() throws {
        let names = Set(
            InfinittyCommandOperationCatalog.operations(in: .presence).map(\.name))
        XCTAssertTrue(names.isSuperset(of: [
            "presence.agent_park", "presence.agent_update",
            "presence.agent_dismiss",
        ]))

        let park = try XCTUnwrap(
            InfinittyCommandOperationGuideCatalog.guide(
                for: "presence.agent_park"))
        XCTAssertEqual(park.requiredArguments.map(\.name), ["agent", "task"])
        XCTAssertTrue(park.summary.contains("calling agent"))

        let update = try XCTUnwrap(
            InfinittyCommandOperationGuideCatalog.guide(
                for: "presence.agent_update"))
        XCTAssertEqual(update.requiredArguments.map(\.name), ["agentId"])
        XCTAssertTrue(update.optionalArguments.map(\.name).contains("recentOutput"))
    }

    func testSecuritySensitiveSettingsMutationRequiresApprovalMetadata() throws {
        let operation = try XCTUnwrap(
            InfinittyCommandOperationCatalog.operation(
                named: "system.settings_set"))
        XCTAssertFalse(operation.effects.readOnly)
        XCTAssertTrue(operation.effects.destructive)
        XCTAssertTrue(operation.effects.idempotent)
        XCTAssertTrue(operation.effects.requiresApproval)

        let request = InfinittyCommandRequest(
            domain: .system,
            requestId: "settings-security-1",
            actions: [
                InfinittyCommandAction(
                    id: "settings", op: operation.name,
                    arguments: [
                        "values": .object([
                            "ai_permission_mode": .string("allow_all"),
                        ]),
                    ]),
            ])
        XCTAssertThrowsError(try InfinittyCommandValidator.validate(request)) {
            XCTAssertEqual(
                $0 as? InfinittyCommandValidationError,
                .idempotencyKeyRequired)
        }
    }

    func testExecutionObjectDecodesOmittedFieldsWithDocumentedDefaults() throws {
        let data = Data(#"{"failureMode":"continue"}"#.utf8)
        let execution = try JSONDecoder().decode(
            InfinittyCommandExecution.self, from: data)
        XCTAssertEqual(execution.failureMode, .continue)
        XCTAssertFalse(execution.dryRun)
        XCTAssertNil(execution.timeoutMilliseconds)

        let dryRun = try JSONDecoder().decode(
            InfinittyCommandExecution.self, from: Data(#"{"dryRun":true}"#.utf8))
        XCTAssertEqual(dryRun.failureMode, .stop)
        XCTAssertTrue(dryRun.dryRun)
    }

    func testBatchAllowsMixedDomainsAndCombinesActualEffects() throws {
        let request = InfinittyCommandRequest(
            domain: .batch, requestId: "mixed-1", idempotencyKey: "mixed-effect",
            actions: [
                InfinittyCommandAction(id: "read", op: "pane.list"),
                InfinittyCommandAction(id: "write", op: "workspace.commit"),
            ])
        try InfinittyCommandValidator.validate(request)
        let effects = try XCTUnwrap(
            InfinittyCommandOperationCatalog.effects(for: request))
        XCTAssertFalse(effects.readOnly)
        XCTAssertTrue(effects.destructive)
        XCTAssertTrue(effects.openWorld)
        XCTAssertTrue(effects.requiresApproval)
        XCTAssertEqual(Set(effects.capabilities), ["app.observe", "workspace.write"])
    }

    func testMutationsRequireIdempotencyKeyUnlessDryRun() throws {
        let mutation = InfinittyCommandRequest(
            domain: .layout, requestId: "split-1",
            actions: [InfinittyCommandAction(id: "split", op: "pane.split")])
        XCTAssertThrowsError(try InfinittyCommandValidator.validate(mutation)) {
            XCTAssertEqual(
                $0 as? InfinittyCommandValidationError, .idempotencyKeyRequired)
        }

        var dryRun = mutation
        dryRun.execution = InfinittyCommandExecution(dryRun: true)
        XCTAssertNoThrow(try InfinittyCommandValidator.validate(dryRun))

        let read = InfinittyCommandRequest(
            domain: .inspect, requestId: "read-1",
            actions: [InfinittyCommandAction(id: "list", op: "pane.list")])
        XCTAssertNoThrow(try InfinittyCommandValidator.validate(read))
    }

    func testValidatorRejectsUnknownMismatchedDuplicateAndUnboundedActions() {
        assertValidationError(
            .unknownOperation("pane.teleport"),
            request: request(domain: .layout, op: "pane.teleport"))
        assertValidationError(
            .operationDomainMismatch(operation: "browser.open", expected: .layout),
            request: request(domain: .layout, op: "browser.open"))

        var duplicate = request(domain: .inspect, op: "pane.list")
        duplicate.actions.append(duplicate.actions[0])
        assertValidationError(.duplicateActionId("action-1"), request: duplicate)

        var tooMany = request(domain: .inspect, op: "pane.list")
        tooMany.actions = (0...InfinittyCommandLimits.maximumActions).map {
            InfinittyCommandAction(id: "action-\($0)", op: "pane.list")
        }
        assertValidationError(
            .tooManyActions(InfinittyCommandLimits.maximumActions + 1),
            request: tooMany)
    }

    func testValidatorRejectsBadIdentifiersTimeoutsAndPreconditions() {
        var invalidID = request(domain: .inspect, op: "pane.list")
        invalidID.requestId = "contains spaces"
        assertValidationError(.invalidRequestId, request: invalidID)

        var invalidKey = request(domain: .layout, op: "pane.split")
        invalidKey.idempotencyKey = "   "
        assertValidationError(.invalidIdempotencyKey, request: invalidKey)

        var invalidTimeout = request(domain: .inspect, op: "pane.list")
        invalidTimeout.execution = InfinittyCommandExecution(timeoutMilliseconds: 0)
        assertValidationError(.invalidTimeout(0), request: invalidTimeout)

        var invalidPrecondition = request(domain: .inspect, op: "pane.list")
        invalidPrecondition.preconditions = InfinittyCommandPreconditions(instanceId: "")
        assertValidationError(
            .invalidPrecondition("instanceId"), request: invalidPrecondition)
    }

    func testValidatorBoundsNestedArgumentsAndTotalRequestSize() {
        var nested: InfinittyJSONValue = .string("leaf")
        for _ in 0...InfinittyCommandLimits.maximumJSONDepth {
            nested = .array([nested])
        }
        var tooDeep = request(domain: .terminal, op: "terminal.run")
        tooDeep.actions[0].arguments = ["nested": nested]
        assertArgumentLimit(request: tooDeep, contains: "nesting")

        var nonFinite = request(domain: .terminal, op: "terminal.run")
        nonFinite.actions[0].arguments = ["number": .number(.infinity)]
        assertArgumentLimit(request: nonFinite, contains: "finite")

        var tooLarge = request(domain: .terminal, op: "terminal.run")
        let chunk = InfinittyJSONValue.string(String(repeating: "a", count: 30_000))
        tooLarge.actions[0].arguments = ["one": chunk, "two": chunk, "three": chunk]
        XCTAssertThrowsError(try InfinittyCommandValidator.validate(tooLarge)) {
            guard case .requestTooLarge = $0 as? InfinittyCommandValidationError else {
                return XCTFail("Expected requestTooLarge, got \($0)")
            }
        }
    }

    func testResponseValidationRejectsContradictoryAndIncompleteFailures() {
        let error = InfinittyCommandError(
            code: "NO_PANE", category: .notFound, message: "Missing pane")
        let contradictory = InfinittyCommandResponse(
            ok: true, requestId: "response-1", error: error)
        XCTAssertThrowsError(try InfinittyCommandValidator.validate(contradictory)) {
            guard case .invalidResponse = $0 as? InfinittyCommandValidationError else {
                return XCTFail("Expected invalidResponse, got \($0)")
            }
        }

        let incomplete = InfinittyCommandResponse.failure(
            requestId: "response-2", error: error,
            results: [InfinittyCommandActionResult(id: "close", status: .failed)])
        XCTAssertThrowsError(try InfinittyCommandValidator.validate(incomplete)) {
            guard case .invalidResponse = $0 as? InfinittyCommandValidationError else {
                return XCTFail("Expected invalidResponse, got \($0)")
            }
        }
    }

    func testResponseAllowsBoundedTerminalOutputLargerThanAnInputArgument() throws {
        let output = String(
            repeating: "x", count: InfinittyCommandLimits.maximumArgumentStringBytes + 1)
        let response = InfinittyCommandResponse.success(
            requestId: "response-output", results: [
                InfinittyCommandActionResult(
                    id: "capture", status: .succeeded,
                    data: .object(["output": .string(output)])),
            ])
        XCTAssertNoThrow(try InfinittyCommandCodec.encodeResponse(response))
    }

    func testCodecRejectsMalformedBase64URLAndOversizedInputBeforeDecoding() {
        XCTAssertThrowsError(try InfinittyCommandCodec.decodeRequestBase64URL("not+url")) {
            XCTAssertEqual($0 as? InfinittyCommandCodecError, .malformedBase64URL)
        }
        let oversized = Data(
            repeating: 0x7B, count: InfinittyCommandLimits.maximumRequestBytes + 1)
        XCTAssertThrowsError(try InfinittyCommandCodec.decodeRequest(oversized)) {
            XCTAssertEqual(
                $0 as? InfinittyCommandCodecError,
                .payloadTooLarge(
                    actual: oversized.count,
                    limit: InfinittyCommandLimits.maximumRequestBytes))
        }
    }

    private func request(
        domain: InfinittyCommandDomain,
        op: String
    ) -> InfinittyCommandRequest {
        InfinittyCommandRequest(
            domain: domain, requestId: "request-1",
            idempotencyKey: domain == .inspect ? nil : "effect-1",
            actions: [InfinittyCommandAction(id: "action-1", op: op)])
    }

    private func assertValidationError(
        _ expected: InfinittyCommandValidationError,
        request: InfinittyCommandRequest,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try InfinittyCommandValidator.validate(request), file: file, line: line
        ) {
            XCTAssertEqual(
                $0 as? InfinittyCommandValidationError, expected,
                file: file, line: line)
        }
    }

    private func assertArgumentLimit(
        request: InfinittyCommandRequest,
        contains text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try InfinittyCommandValidator.validate(request), file: file, line: line
        ) {
            guard case .argumentLimitExceeded(_, let reason) =
                    $0 as? InfinittyCommandValidationError else {
                return XCTFail("Expected argumentLimitExceeded, got \($0)", file: file, line: line)
            }
            XCTAssertTrue(reason.contains(text), file: file, line: line)
        }
    }
}
