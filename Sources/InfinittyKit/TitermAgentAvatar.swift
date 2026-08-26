import BlobatarSwiftUI
import Foundation
import SwiftUI

/// One agent's face, drawn by BlobatarKit.
///
/// The seed is the agent's name, so the same agent resolves to the same
/// creature — silhouette, features and hue — in every surface that shows it:
/// the roster row, a transcript byline, and the queue's read receipts. That
/// makes the avatar itself the identity cue, which matters most in the
/// receipt stack, where the avatar is all there is to go on.
///
/// This replaced a two-letter `ShadcnAvatar` tinted by roster position. That
/// tint cycled five chart colours, so a sixth agent wore the first one's
/// colour and reordering the roster restyled every chip after the moved one.
/// Blobatar takes both the character and its hue off the seed, so colour is a
/// property of the agent rather than of its current row.
struct TitermAgentAvatar: View {
    /// What this agent is doing right now.
    ///
    /// The case picks both the held expression and how much motion the avatar
    /// is allowed to spend, which is a real cost decision and not only a
    /// stylistic one — see `animation` below.
    enum Activity: Equatable {
        /// On the roster and available, but not mid-turn.
        case idle
        /// Taking a turn right now.
        case working
        /// Queued behind another turn and not started yet.
        case waiting
        /// Switched off, or an archived turn's author. Fully static.
        case resting

        var expression: BlobatarExpression? {
            switch self {
            // `.thinking` is the one pose here that carries a `rock`
            // amplitude, so BlobatarKit keeps a timeline running for it even
            // under `.hover`. That is exactly what a live turn should look
            // like, and exactly what the other three cases must avoid.
            case .working: .thinking
            case .waiting, .resting: .sleepy
            case .idle: nil
            }
        }

        var animation: BlobatarAnimation {
            switch self {
            case .working: .always
            // `.hover` parks the `TimelineView` until the pointer is actually
            // over the avatar, so a long transcript of hover-animated bylines
            // costs nothing at rest.
            case .idle, .waiting: .hover
            case .resting: .none
            }
        }
    }

    let name: String
    var size: CGFloat = 24
    var activity: Activity = .idle
    /// A filled circle behind the character, matching the silhouette the
    /// old avatar had. Keep it on wherever avatars overlap or sit on a
    /// tinted chip; two backdrop-less characters at -6pt spacing read as one
    /// smudge rather than two agents.
    var showsBackdrop: Bool = true

    var body: some View {
        BlobatarView(
            seed: Self.seed(for: name),
            size: Double(max(1, size)),
            backdrop: showsBackdrop ? .circle : nil,
            animation: activity.animation,
            expression: activity.expression,
            // Eyes follow the pointer, but only while it is over this avatar,
            // so gaze never wakes the timeline of an avatar nobody is
            // pointing at.
            pointerGaze: true,
            accessibilityLabel: name.isEmpty ? "Agent" : name
        )
        .frame(width: size, height: size)
    }

    /// The stable seed for an agent name.
    ///
    /// Case-folded and whitespace-trimmed so a rename that only changes
    /// capitalisation, or a name that arrives padded from a peer, keeps the
    /// same face. This matches how `TitermMessageView.agentColorSlot` already
    /// folds an author name for its bubble tint.
    static func seed(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "agent" : trimmed.lowercased()
    }
}
