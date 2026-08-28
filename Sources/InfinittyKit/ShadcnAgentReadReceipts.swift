import AIElementsUI
import ShadcnUI
import SwiftUI

/// One agent's read state for a shared queued turn.
struct TitermAgentReceipt: Identifiable, Equatable {
    let id: String
    let name: String
    let isRead: Bool
    /// True only while this agent owns a live lane for this request. `isRead`
    /// deliberately survives completion; using it as activity made every
    /// agent that had already answered look as busy as the current responder.
    let isActive: Bool

    var avatarActivity: TitermAgentAvatar.Activity {
        if isActive { return .working }
        return isRead ? .resting : .waiting
    }

    var avatarOpacity: Double {
        if isActive { return 1 }
        return isRead ? 0.58 : 0.34
    }

    var pulses: Bool { isActive }

    var stateLabel: String {
        if isActive { return "active" }
        return isRead ? "completed" : "waiting"
    }
}

/// One visible queue row, even when the request fans out to several agents.
struct TitermQueuedPromptGroup: Identifiable, Equatable {
    let id: String
    let text: String
    let agents: [TitermAgentReceipt]

    var readCount: Int { agents.filter(\.isRead).count }
    /// A read receipt means that lane has started. Pending groups have no
    /// read lanes yet and are therefore safe to edit or reorder.
    var isRunning: Bool { agents.contains(where: \.isRead) }
    var isEditable: Bool { !isRunning }
    var isFullyRead: Bool {
        !agents.isEmpty && agents.allSatisfy(\.isRead)
    }

    var accessibilityValue: String {
        guard !agents.isEmpty else { return "Waiting" }
        return agents.map { "\($0.name), \($0.stateLabel)" }
            .joined(separator: "; ")
    }

    /// Fallback for callers that only provide ShadKit's flat queue model.
    /// The live Titerm host supplies group-aware rows from PetAssistant.
    static func fallback(from items: [AIAssistantQueuedItem]) -> [Self] {
        items.map { item in
            let agent = item.agentLabel.map {
                TitermAgentReceipt(
                    id: $0, name: $0, isRead: item.isRunning,
                    isActive: item.isRunning)
            }
            return Self(
                id: item.id,
                text: item.text,
                agents: agent.map { [$0] } ?? [])
        }
    }
}

/// Compact overlapping avatars for live agent read receipts.
struct TitermAgentReceiptStack: View {
    let agents: [TitermAgentReceipt]

    @Environment(\.shadcnPalette) private var palette

    var body: some View {
        HStack(spacing: -6) {
            ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                avatar(agent, index: index)
            }
        }
        .padding(.leading, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agent read receipts")
        .accessibilityValue(
            agents.map { "\($0.name): \($0.stateLabel)" }
                .joined(separator: ", ")
        )
        .help(agents.map { "\($0.name): \($0.stateLabel)" }
            .joined(separator: " · "))
        .animation(.easeOut(duration: 0.18), value: agents)
    }

    private func avatar(_ agent: TitermAgentReceipt, index: Int) -> some View {
        let color = chartColor(at: index)
        return ZStack(alignment: .bottomTrailing) {
            TitermAgentAvatar(
                name: agent.name,
                size: 24,
                activity: agent.avatarActivity
            )
            .modifier(TitermAgentActivityPulse(isActive: agent.pulses))
            .opacity(agent.avatarOpacity)
            .overlay {
                Circle()
                    .stroke(
                        agent.isRead
                            ? color
                            : palette.mutedForeground.opacity(0.35),
                        lineWidth: 1.5)
            }

            if agent.isRead {
                ZStack {
                    Circle().fill(palette.primary)
                    ShadcnIconView(ShadcnIcon.check, size: 7)
                        .foregroundStyle(palette.primaryForeground)
                }
                .frame(width: 9, height: 9)
                .overlay {
                    Circle().stroke(palette.background, lineWidth: 1)
                }
                .offset(x: 3, y: 3)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(agent.name), \(agent.stateLabel)")
    }

    private func chartColor(at index: Int) -> Color {
        [palette.chart1, palette.chart2, palette.chart3, palette.chart4, palette.chart5][
            index % 5]
    }

}

/// A restrained scale pulse on the one avatar that currently owns work. The
/// Blobatar pose supplies character motion; this 3% breath makes activity
/// legible even at the 24pt receipt size without moving the stack around.
private struct TitermAgentActivityPulse: ViewModifier {
    let isActive: Bool
    @State private var expanded = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isActive && expanded ? 1.03 : 0.97)
            .animation(
                isActive
                    ? .easeInOut(duration: 0.72).repeatForever(autoreverses: true)
                    : .easeOut(duration: 0.16),
                value: expanded)
            .onAppear { updatePulse() }
            .onChange(of: isActive) { _, _ in updatePulse() }
    }

    private func updatePulse() {
        if isActive {
            DispatchQueue.main.async { expanded = true }
        } else {
            expanded = false
        }
    }
}
