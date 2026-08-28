import CryptoKit
import Foundation

/// The decisions Infinitty can return through a provider's native approval
/// protocol. A request advertises the subset its provider can actually honor.
enum AssistantApprovalDecision: String, CaseIterable, Sendable, Equatable, Hashable {
    case allowOnce = "allow-once"
    case allowSession = "allow-session"
    case allowAlways = "allow-always"
    case deny
    case cancel
}

/// One provider request for authority that the current run does not yet have.
///
/// `scopeID` is the backend-conversation epoch, not a display-thread id. This
/// keeps approvals from leaking across retries, agents, or simultaneous Chats.
struct AssistantApprovalRequest: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable, Equatable {
        case toolUse = "tool-use"
        case commandExecution = "command-execution"
        case fileChange = "file-change"
        case permissions
    }

    let id: String
    let scopeID: String
    let provider: String
    let kind: Kind
    let toolName: String
    let input: String?
    let reason: String?
    let availableDecisions: [AssistantApprovalDecision]
    let createdAt: Date

    init(
        id: String = UUID().uuidString.lowercased(),
        scopeID: String,
        provider: String,
        kind: Kind,
        toolName: String,
        input: String? = nil,
        reason: String? = nil,
        availableDecisions: [AssistantApprovalDecision] = [
            .allowOnce, .allowSession, .deny,
        ],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.scopeID = scopeID
        self.provider = provider
        self.kind = kind
        self.toolName = toolName
        self.input = input
        self.reason = reason
        self.availableDecisions = Self.normalizedDecisions(availableDecisions)
        self.createdAt = createdAt
    }

    var message: String {
        if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reason.isEmpty {
            return reason
        }
        return "\(provider) wants to use \(toolName)."
    }

    var supportsSessionApproval: Bool {
        availableDecisions.contains(.allowSession)
    }

    var supportsAlwaysApproval: Bool {
        availableDecisions.contains(.allowAlways)
    }

    private static func normalizedDecisions(
        _ decisions: [AssistantApprovalDecision]
    ) -> [AssistantApprovalDecision] {
        var seen = Set<AssistantApprovalDecision>()
        var result = decisions.filter { decision in
            decision != .cancel && seen.insert(decision).inserted
        }
        if !result.contains(.deny) { result.append(.deny) }
        return result
    }
}

struct AssistantApprovalEvent: Sendable, Equatable {
    enum State: String, Sendable, Equatable {
        case requested
        case resolved
        case expired
        case cancelled
    }

    let request: AssistantApprovalRequest
    let state: State
    let decision: AssistantApprovalDecision?
}

/// Scope-aware delivery of approval lifecycle changes to Chat surfaces.
enum AssistantApprovalEventBus {
    typealias Handler = @MainActor (AssistantApprovalEvent) -> Void

    final class Subscription: @unchecked Sendable {
        private let lock = NSLock()
        private var id: UUID?

        fileprivate init(id: UUID) { self.id = id }

        func cancel() {
            lock.lock()
            let currentID = id
            id = nil
            lock.unlock()
            guard let currentID else { return }
            AssistantApprovalEventBus.removeSubscription(id: currentID)
        }

        deinit { cancel() }
    }

    private final class Subscriber: @unchecked Sendable {
        let scopeID: String?
        let order: UInt64
        private let handler: Handler
        private let lock = NSRecursiveLock()
        private var isActive = true

        init(scopeID: String?, order: UInt64, handler: @escaping Handler) {
            self.scopeID = scopeID
            self.order = order
            self.handler = handler
        }

        @MainActor
        func deliver(_ event: AssistantApprovalEvent) {
            lock.lock()
            defer { lock.unlock() }
            guard isActive else { return }
            handler(event)
        }

        func cancel() {
            lock.lock()
            isActive = false
            lock.unlock()
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var subscribers: [UUID: Subscriber] = [:]
    nonisolated(unsafe) private static var nextOrder: UInt64 = 0

    static func subscribe(
        scopeID: String? = nil,
        _ handler: @escaping Handler
    ) -> Subscription {
        let id = UUID()
        lock.lock()
        let subscriber = Subscriber(
            scopeID: scopeID, order: nextOrder, handler: handler)
        nextOrder &+= 1
        subscribers[id] = subscriber
        lock.unlock()
        return Subscription(id: id)
    }

    static func publish(_ event: AssistantApprovalEvent) {
        lock.lock()
        let current = subscribers.values
            .filter { $0.scopeID == nil || $0.scopeID == event.request.scopeID }
            .sorted { $0.order < $1.order }
        lock.unlock()

        guard !current.isEmpty else { return }
        let delivery: @MainActor @Sendable () -> Void = {
            for subscriber in current { subscriber.deliver(event) }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { delivery() }
        } else {
            DispatchQueue.main.async(execute: delivery)
        }
    }

    private static func removeSubscription(id: UUID) {
        lock.lock()
        let subscriber = subscribers.removeValue(forKey: id)
        lock.unlock()
        subscriber?.cancel()
    }
}

/// Owns pending provider prompts and exact-tool session grants.
///
/// Provider adapters submit here and receive one terminal callback. UI code
/// resolves by both request id and scope, so a stale card cannot approve work
/// in another Chat. Callbacks and event publication always happen outside the
/// lock because either path may synchronously re-enter the broker.
final class AssistantApprovalBroker: @unchecked Sendable {
    static let shared = AssistantApprovalBroker()
    static let defaultTimeout: TimeInterval = 10 * 60

    /// What an unanswered prompt does, mirrored from config.
    struct TimeoutPolicy: Sendable, Equatable {
        /// Seconds to wait. Zero or negative means wait indefinitely.
        var seconds: TimeInterval
        /// The decision an expired prompt resolves to.
        var action: AssistantApprovalDecision

        static let standard = TimeoutPolicy(
            seconds: AssistantApprovalBroker.defaultTimeout, action: .cancel)
    }

    nonisolated(unsafe) private static var storedPolicy = TimeoutPolicy.standard
    private static let policyLock = NSLock()

    static var timeoutPolicy: TimeoutPolicy {
        get {
            policyLock.lock(); defer { policyLock.unlock() }
            return storedPolicy
        }
        set {
            policyLock.lock(); storedPolicy = newValue; policyLock.unlock()
        }
    }

    /// Default-argument hook so existing callers pick up the configured value
    /// at call time rather than baking in the old constant.
    static var configuredTimeout: TimeInterval { timeoutPolicy.seconds }

    typealias Completion = @Sendable (AssistantApprovalDecision) -> Void

    private struct SessionGrant: Hashable {
        let scopeID: String
        let provider: String
        let kind: AssistantApprovalRequest.Kind
        let toolName: String
        let inputDigest: String
    }

    private final class Pending: @unchecked Sendable {
        let request: AssistantApprovalRequest
        let completion: Completion
        var timeoutWorkItem: DispatchWorkItem?

        init(request: AssistantApprovalRequest, completion: @escaping Completion) {
            self.request = request
            self.completion = completion
        }
    }

    private let lock = NSLock()
    private var pendingByID: [String: Pending] = [:]
    private var sessionGrants: [SessionGrant: AssistantApprovalDecision] = [:]

    init() {}

    /// Synchronous adapter for line-oriented local transports such as the MCP
    /// app-control socket. Only the socket client thread waits; AppKit and the
    /// provider bridge queues remain free to render and resolve the request.
    func requestBlocking(
        _ request: AssistantApprovalRequest,
        timeout: TimeInterval = AssistantApprovalBroker.configuredTimeout
    ) -> AssistantApprovalDecision {
        let result = BlockingDecision()
        let completed = DispatchSemaphore(value: 0)
        self.request(request, timeout: timeout) { decision in
            result.set(decision)
            completed.signal()
        }
        let deadline: DispatchTime = timeout > 0
            ? .now() + timeout + 1
            : .distantFuture
        if completed.wait(timeout: deadline) != .success {
            _ = cancel(id: request.id, scopeID: request.scopeID)
            return .cancel
        }
        return result.value ?? .cancel
    }

    func request(
        _ request: AssistantApprovalRequest,
        timeout: TimeInterval = AssistantApprovalBroker.configuredTimeout,
        completion: @escaping Completion
    ) {
        let grant = sessionGrant(for: request)
        var immediateDecision: AssistantApprovalDecision?
        var inserted: Pending?

        // Auto / Always / YOLO decide without ever showing a prompt.
        let modeDecision = ProviderPermissionPolicy.mode.automaticDecision
            .flatMap { decision -> AssistantApprovalDecision? in
                if request.availableDecisions.contains(decision) { return decision }
                // Fall back to the closest thing this provider actually offers.
                return request.availableDecisions.first { $0 != .deny && $0 != .cancel }
            }

        lock.lock()
        if let modeDecision {
            immediateDecision = modeDecision
        } else if let grantedDecision = sessionGrants[grant],
                  request.availableDecisions.contains(grantedDecision) {
            immediateDecision = grantedDecision
        } else if pendingByID[request.id] != nil {
            immediateDecision = .deny
        } else {
            let pending = Pending(request: request, completion: completion)
            pendingByID[request.id] = pending
            inserted = pending
        }
        lock.unlock()

        if let immediateDecision {
            completion(immediateDecision)
            return
        }
        guard let inserted else { return }

        let workItem = DispatchWorkItem { [weak self] in
            self?.expire(requestID: request.id)
        }
        lock.lock()
        if pendingByID[request.id] === inserted {
            inserted.timeoutWorkItem = workItem
        }
        lock.unlock()
        if timeout > 0 {
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + timeout, execute: workItem)
        }
        AssistantApprovalEventBus.publish(AssistantApprovalEvent(
            request: request, state: .requested, decision: nil))
    }

    @discardableResult
    func resolve(
        id: String,
        scopeID: String,
        decision: AssistantApprovalDecision
    ) -> Bool {
        let result: Pending?
        lock.lock()
        if let pending = pendingByID[id], pending.request.scopeID == scopeID,
           pending.request.availableDecisions.contains(decision) {
            result = pendingByID.removeValue(forKey: id)
            if decision == .allowSession || decision == .allowAlways {
                sessionGrants[sessionGrant(for: pending.request)] = decision
            }
        } else {
            result = nil
        }
        lock.unlock()

        guard let result else { return false }
        result.timeoutWorkItem?.cancel()
        AssistantApprovalEventBus.publish(AssistantApprovalEvent(
            request: result.request, state: .resolved, decision: decision))
        result.completion(decision)
        return true
    }

    /// Cancel every pending prompt and session grant owned by one backend
    /// epoch. Used when the user stops, replaces, or closes that Chat run.
    func cancel(scopeID: String) {
        let removed: [Pending]
        lock.lock()
        let ids = pendingByID.compactMap { key, value in
            value.request.scopeID == scopeID ? key : nil
        }
        removed = ids.compactMap { pendingByID.removeValue(forKey: $0) }
        sessionGrants = sessionGrants.filter { entry in
            entry.key.scopeID != scopeID
        }
        lock.unlock()

        for pending in removed {
            pending.timeoutWorkItem?.cancel()
            AssistantApprovalEventBus.publish(AssistantApprovalEvent(
                request: pending.request, state: .cancelled, decision: .cancel))
            pending.completion(.cancel)
        }
    }

    @discardableResult
    func cancel(id: String, scopeID: String) -> Bool {
        let removed: Pending?
        lock.lock()
        if let pending = pendingByID[id], pending.request.scopeID == scopeID {
            removed = pendingByID.removeValue(forKey: id)
        } else {
            removed = nil
        }
        lock.unlock()
        guard let removed else { return false }
        removed.timeoutWorkItem?.cancel()
        AssistantApprovalEventBus.publish(AssistantApprovalEvent(
            request: removed.request, state: .cancelled, decision: .cancel))
        removed.completion(.cancel)
        return true
    }

    func pendingRequests(scopeID: String) -> [AssistantApprovalRequest] {
        lock.lock()
        let requests = pendingByID.values
            .map(\.request)
            .filter { $0.scopeID == scopeID }
            .sorted { $0.createdAt < $1.createdAt }
        lock.unlock()
        return requests
    }

    func hasPending(scopeID: String?) -> Bool {
        guard let scopeID else { return false }
        lock.lock()
        let result = pendingByID.values.contains {
            $0.request.scopeID == scopeID
        }
        lock.unlock()
        return result
    }

    private func expire(requestID: String) {
        let pending: Pending?
        lock.lock()
        pending = pendingByID.removeValue(forKey: requestID)
        lock.unlock()
        guard let pending else { return }
        var decision = Self.timeoutPolicy.action
        if !pending.request.availableDecisions.contains(decision),
           decision != .cancel
        {
            // The provider cannot honor the configured action; fail closed
            // rather than silently upgrading to something it does support.
            decision = .cancel
        }
        if decision == .allowSession || decision == .allowAlways {
            lock.lock()
            sessionGrants[sessionGrant(for: pending.request)] = decision
            lock.unlock()
        }
        AssistantApprovalEventBus.publish(AssistantApprovalEvent(
            request: pending.request, state: .expired, decision: decision))
        pending.completion(decision)
    }

    private func sessionGrant(
        for request: AssistantApprovalRequest
    ) -> SessionGrant {
        SessionGrant(
            scopeID: request.scopeID,
            provider: request.provider.lowercased(),
            kind: request.kind,
            toolName: request.toolName,
            inputDigest: Self.digest(request.input))
    }

    static func digest(_ input: String?) -> String {
        let bytes = Data((input ?? "").utf8)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private final class BlockingDecision: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: AssistantApprovalDecision?

        var value: AssistantApprovalDecision? {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func set(_ decision: AssistantApprovalDecision) {
            lock.lock()
            storage = decision
            lock.unlock()
        }
    }
}

/// Bounded JSON framing used between the bundled MCP process and the app.
enum AssistantApprovalControlCodec {
    private static let maximumStringBytes = 16_000

    enum DecodeError: LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let message): message
            }
        }
    }

    static func decodeRequest(
        _ encoded: String
    ) -> Result<AssistantApprovalRequest, DecodeError> {
        let payload: [String: Any]
        switch BrowserControlCodec.decode(encoded) {
        case .success(let decoded): payload = decoded
        case .failure(let error):
            return .failure(.invalid(error.localizedDescription))
        }
        guard (payload["v"] as? Int) == 1 else {
            return .failure(.invalid("Approval request version is unsupported."))
        }
        guard let id = bounded(payload["id"] as? String),
              UUID(uuidString: id) != nil else {
            return .failure(.invalid("Approval request id must be a UUID."))
        }
        guard let scopeID = bounded(payload["scopeID"] as? String),
              !scopeID.isEmpty else {
            return .failure(.invalid("Approval request has no conversation scope."))
        }
        guard let provider = bounded(payload["provider"] as? String),
              !provider.isEmpty else {
            return .failure(.invalid("Approval request has no provider."))
        }
        guard let toolName = bounded(payload["toolName"] as? String),
              !toolName.isEmpty else {
            return .failure(.invalid("Approval request has no tool name."))
        }
        guard let rawKind = payload["kind"] as? String,
              let kind = AssistantApprovalRequest.Kind(rawValue: rawKind) else {
            return .failure(.invalid("Approval request kind is unsupported."))
        }
        let input = bounded(payload["input"] as? String)
        let reason = bounded(payload["reason"] as? String)
        let decisions = (payload["availableDecisions"] as? [String])?
            .compactMap(AssistantApprovalDecision.init(rawValue:))
            ?? [.allowOnce, .allowSession, .deny]
        return .success(AssistantApprovalRequest(
            id: id,
            scopeID: scopeID,
            provider: provider,
            kind: kind,
            toolName: toolName,
            input: input,
            reason: reason,
            availableDecisions: decisions))
    }

    static func response(decision: AssistantApprovalDecision) -> String {
        BrowserControlCodec.response(result: ["decision": decision.rawValue])
    }

    static func response(error: String) -> String {
        BrowserControlCodec.response(
            error: "approval_unavailable", message: error)
    }

    private static func bounded(_ value: String?) -> String? {
        guard let value, !value.isEmpty,
              value.utf8.count <= maximumStringBytes else { return nil }
        return value
    }
}
