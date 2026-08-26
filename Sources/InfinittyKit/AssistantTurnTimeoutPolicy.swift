import Foundation

/// Shared safety bounds for native agent-provider turns.
///
/// `defaultInactivitySeconds` is reset by meaningful provider activity. The
/// absolute duration remains a separate fail-safe so a continuously noisy
/// child cannot retain a run forever.
enum AssistantTurnTimeoutPolicy {
    /// Inactivity window: if Claude produces no output for this duration,
    /// the turn fails. Long-running operations (builds, async workflows)
    /// legitimately stay silent; dial this per-config with ai-turn-timeout.
    /// Reduced from 300s to 60s to prevent hung processes from freezing
    /// the UI for 5 minutes — conversation isolation ensures other panels
    /// remain responsive if one bridge hangs.
    static let defaultInactivitySeconds: TimeInterval = 60
    static let maximumTurnDurationSeconds: TimeInterval = 30 * 60
}
