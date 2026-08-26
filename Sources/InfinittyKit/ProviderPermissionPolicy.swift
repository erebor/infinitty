import Foundation

/// How much authority a Chat grants its agent before asking.
///
/// `ask`, `auto` and `always` are resolved inside Infinitty when a request
/// arrives, so switching between them takes effect immediately. `yolo` is
/// different in kind: it is a launch flag baked into the provider's argv
/// (`--dangerously-skip-permissions` and friends), so the provider never
/// raises an approval at all — changing to or from it only takes effect the
/// next time that bridge is spawned.
enum AssistantPermissionMode: String, CaseIterable, Sendable, Equatable {
    /// Prompt for every request. The default.
    case ask
    /// Approve each request as it arrives, once, without prompting.
    case auto
    /// Approve and remember for the rest of the session.
    case always
    /// Launch the provider with its own permission checks disabled.
    case yolo

    var title: String {
        switch self {
        case .ask: "Ask"
        case .auto: "Auto"
        case .always: "Always"
        case .yolo: "YOLO"
        }
    }

    var summary: String {
        switch self {
        case .ask: "Prompt me for every tool call."
        case .auto: "Approve each call once, no prompt."
        case .always: "Approve and remember for this session."
        case .yolo: "Skip permission checks entirely. Applies on next run."
        }
    }

    var symbol: String {
        switch self {
        case .ask: "shield.lefthalf.filled"
        case .auto: "shield"
        case .always: "shield.fill"
        case .yolo: "exclamationmark.shield.fill"
        }
    }

    /// The decision an arriving request resolves to without prompting,
    /// or nil when the person should be asked.
    var automaticDecision: AssistantApprovalDecision? {
        switch self {
        case .ask: nil
        case .auto: .allowOnce
        case .always: .allowSession
        // Nothing to decide: the provider was launched without approvals.
        case .yolo: .allowAlways
        }
    }

    var isDangerous: Bool { self == .yolo }
}

/// Fail-closed launch policy shared by provider adapters.
///
/// Provider "danger" modes are never inferred from the absence of a setting.
/// The temporary environment opt-in exists for compatibility while Channel
/// capability grants and consent receipts are wired through the provider
/// broker; only the exact value `1` enables it.
enum ProviderPermissionPolicy {
    /// Mode chosen in the UI, mirrored here so the spawn paths below can read
    /// it without reaching for AppKit. Set from config on load and whenever the
    /// shield picker changes.
    nonisolated(unsafe) private static var storedMode: AssistantPermissionMode = .ask
    private static let modeLock = NSLock()

    static var mode: AssistantPermissionMode {
        get { modeLock.lock(); defer { modeLock.unlock() }; return storedMode }
        set { modeLock.lock(); storedMode = newValue; modeLock.unlock() }
    }

    static func allowsDangerBypass(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        // The env opt-in stays for compatibility; the UI mode is the new path.
        mode == .yolo || environment["INFINITTY_AI_YOLO"] == "1"
    }

    static func codexSandboxMode(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        allowsDangerBypass(environment: environment)
            ? "danger-full-access"
            : "workspace-write"
    }

    static func codexApprovalPolicy(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        allowsDangerBypass(environment: environment) ? "never" : "on-request"
    }

    static func claudePermissionArguments(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        allowsDangerBypass(environment: environment)
            ? ["--dangerously-skip-permissions"]
            : []
    }

    static func hermesACPArguments(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        allowsDangerBypass(environment: environment)
            ? ["acp", "--accept-hooks"]
            : ["acp"]
    }
}

extension ProviderPermissionPolicy {
    /// Mirror the permission settings out of config into the two places that
    /// read them: the spawn paths here, and the approval broker.
    static func apply(_ config: AppConfig) {
        let resolved = AssistantPermissionMode(rawValue: config.aiPermissionMode) ?? .ask
        mode = resolved
        #if canImport(SwiftUI)
        if Thread.isMainThread {
            MainActor.assumeIsolated { AssistantPermissionModeStore.shared.adopt(resolved) }
        }
        #endif
        AssistantApprovalBroker.timeoutPolicy = AssistantApprovalBroker.TimeoutPolicy(
            seconds: config.aiApprovalTimeout
                ?? AssistantApprovalBroker.defaultTimeout,
            action: AssistantApprovalDecision(
                rawValue: config.aiApprovalTimeoutAction) ?? .cancel)
    }
}

#if canImport(SwiftUI)
import ShadcnUI
import SwiftUI

/// Observable mirror of the permission mode for the composer's shield control.
///
/// The mode has three homes — the config file, `ProviderPermissionPolicy` (read
/// by the spawn paths), and the approval broker — so it lives in one place that
/// updates all of them.
@MainActor
final class AssistantPermissionModeStore: ObservableObject {
    static let shared = AssistantPermissionModeStore()

    @Published private(set) var mode: AssistantPermissionMode = .ask

    private init() {
        mode = ProviderPermissionPolicy.mode
    }

    /// Adopt a mode loaded from config without writing it back out.
    func adopt(_ newMode: AssistantPermissionMode) {
        guard newMode != mode else { return }
        mode = newMode
    }

    /// Change the mode from the UI: update the live policy and persist it.
    func select(_ newMode: AssistantPermissionMode) {
        guard newMode != mode else { return }
        mode = newMode
        ProviderPermissionPolicy.mode = newMode
        var config = AppConfig.load()
        config.aiPermissionMode = newMode.rawValue
        try? config.saveAll()
    }

    var options: [ShadcnSelectOption<String>] {
        AssistantPermissionMode.allCases.map {
            ShadcnSelectOption(
                value: $0.rawValue, label: $0.title, systemImage: $0.symbol)
        }
    }

    var selection: Binding<String?> {
        Binding(
            get: { self.mode.rawValue },
            set: { raw in
                guard let raw, let value = AssistantPermissionMode(rawValue: raw)
                else { return }
                self.select(value)
            })
    }
}
#endif
