import XCTest

@testable import InfinittyKit

/// The approval timeout decides on the person's behalf, so its behaviour is
/// worth pinning down: it must honour the configured action, must fail closed
/// when a provider cannot honour it, and must not fire at all when disabled.
final class AssistantApprovalTimeoutTests: XCTestCase {
    private var savedPolicy: AssistantApprovalBroker.TimeoutPolicy!
    private var savedMode: AssistantPermissionMode!

    override func setUp() {
        super.setUp()
        savedPolicy = AssistantApprovalBroker.timeoutPolicy
        savedMode = ProviderPermissionPolicy.mode
        ProviderPermissionPolicy.mode = .ask
    }

    override func tearDown() {
        AssistantApprovalBroker.timeoutPolicy = savedPolicy
        ProviderPermissionPolicy.mode = savedMode
        super.tearDown()
    }

    private func makeRequest(
        id: String,
        decisions: [AssistantApprovalDecision] = [.allowOnce, .allowSession, .deny]
    ) -> AssistantApprovalRequest {
        AssistantApprovalRequest(
            id: id,
            scopeID: "scope-\(id)",
            provider: "test",
            kind: .toolUse,
            toolName: "Write",
            availableDecisions: decisions)
    }

    func testExpiryUsesConfiguredAction() {
        AssistantApprovalBroker.timeoutPolicy = .init(
            seconds: 0.05, action: .allowOnce)
        let broker = AssistantApprovalBroker()
        let decided = expectation(description: "resolved")
        var decision: AssistantApprovalDecision?

        broker.request(makeRequest(id: "a"), timeout: 0.05) {
            decision = $0
            decided.fulfill()
        }

        wait(for: [decided], timeout: 2)
        XCTAssertEqual(decision, .allowOnce)
    }

    func testExpiryFailsClosedWhenProviderCannotHonorAction() {
        // Configured to approve, but this provider only offers deny/cancel.
        AssistantApprovalBroker.timeoutPolicy = .init(
            seconds: 0.05, action: .allowSession)
        let broker = AssistantApprovalBroker()
        let decided = expectation(description: "resolved")
        var decision: AssistantApprovalDecision?

        broker.request(makeRequest(id: "b", decisions: [.deny]), timeout: 0.05) {
            decision = $0
            decided.fulfill()
        }

        wait(for: [decided], timeout: 2)
        XCTAssertEqual(decision, .cancel, "must not upgrade to an unsupported approval")
    }

    func testZeroTimeoutNeverExpires() {
        AssistantApprovalBroker.timeoutPolicy = .init(seconds: 0, action: .deny)
        let broker = AssistantApprovalBroker()
        let resolved = expectation(description: "must not resolve")
        resolved.isInverted = true

        broker.request(makeRequest(id: "c"), timeout: 0) { _ in resolved.fulfill() }

        wait(for: [resolved], timeout: 0.4)
    }

    func testAutoModeApprovesWithoutPrompting() {
        ProviderPermissionPolicy.mode = .auto
        let broker = AssistantApprovalBroker()
        let decided = expectation(description: "resolved")
        var decision: AssistantApprovalDecision?

        broker.request(makeRequest(id: "d"), timeout: 30) {
            decision = $0
            decided.fulfill()
        }

        wait(for: [decided], timeout: 1)
        XCTAssertEqual(decision, .allowOnce)
    }

    func testAlwaysModeGrantsForTheSession() {
        ProviderPermissionPolicy.mode = .always
        let broker = AssistantApprovalBroker()
        let decided = expectation(description: "resolved")
        var decision: AssistantApprovalDecision?

        broker.request(makeRequest(id: "e"), timeout: 30) {
            decision = $0
            decided.fulfill()
        }

        wait(for: [decided], timeout: 1)
        XCTAssertEqual(decision, .allowSession)
    }

    func testAskModeStillPrompts() {
        ProviderPermissionPolicy.mode = .ask
        let broker = AssistantApprovalBroker()
        let resolved = expectation(description: "must wait for a human")
        resolved.isInverted = true

        broker.request(makeRequest(id: "f"), timeout: 0) { _ in resolved.fulfill() }

        wait(for: [resolved], timeout: 0.4)
    }

    func testModeFallsBackWhenPreferredDecisionIsUnavailable() {
        // Always wants allow-session; this provider only offers allow-once.
        ProviderPermissionPolicy.mode = .always
        let broker = AssistantApprovalBroker()
        let decided = expectation(description: "resolved")
        var decision: AssistantApprovalDecision?

        broker.request(makeRequest(id: "g", decisions: [.allowOnce, .deny]), timeout: 30) {
            decision = $0
            decided.fulfill()
        }

        wait(for: [decided], timeout: 1)
        XCTAssertEqual(decision, .allowOnce)
    }
}
