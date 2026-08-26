import Foundation

struct ChannelPopoverProjection: Equatable {
    struct Member: Equatable {
        let endpointID: String
        let name: String
        let detail: String
        let symbolName: String
        let statusText: String
        let statusSymbolName: String
        let isWaiting: Bool
    }

    struct Activity: Equatable {
        let author: String
        let text: String
    }

    let title: String
    let summary: String
    let members: [Member]
    let activity: [Activity]

    init(channel: CollaborationChannelState) {
        title = channel.name
        let endpoints = channel.endpoints.filter { $0.kind != .channel }
        summary = "\(endpoints.count) connected pane"
            + (endpoints.count == 1 ? "" : "s")
            + " · revision \(channel.revision)"

        let participants = Dictionary(
            uniqueKeysWithValues: channel.participants.map { ($0.id, $0) })
        let plan = Dictionary(uniqueKeysWithValues: channel.plan.map { ($0.id, $0) })

        members = endpoints.map { endpoint in
            let participant = endpoint.participantID.flatMap { participants[$0] }
            let name = participant?.displayName ?? endpoint.label
            let detail = [participant?.role, Self.providerDetail(participant)]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            let status = Self.status(
                participantID: endpoint.participantID,
                channel: channel,
                plan: plan,
                participants: participants)
            return Member(
                endpointID: endpoint.id,
                name: name,
                detail: detail.isEmpty ? endpoint.kind.rawValue.capitalized : detail,
                symbolName: Self.symbolName(for: endpoint.kind),
                statusText: status.text,
                statusSymbolName: status.symbol,
                isWaiting: status.waiting)
        }

        activity = channel.messages.suffix(4).map { message in
            Activity(
                author: participants[message.authorID]?.displayName
                    ?? Self.readableAuthor(message.authorID),
                text: Self.singleLine(message.text))
        }
    }

    private static func status(
        participantID: String?,
        channel: CollaborationChannelState,
        plan: [String: CollaborationPlanItem],
        participants: [String: CollaborationParticipant]
    ) -> (text: String, symbol: String, waiting: Bool) {
        guard let participantID else {
            return ("Connected", "circle.fill", false)
        }
        let owned = channel.plan.filter { $0.ownerID == participantID }
        if let blocked = owned.first(where: { $0.status == .blocked }) {
            let dependencyOwner = blocked.dependencyIDs
                .compactMap { plan[$0] }
                .first { $0.status != .completed }?
                .ownerID
            if let dependencyOwner,
               dependencyOwner != participantID,
               let name = participants[dependencyOwner]?.displayName
            {
                return ("Waiting on \(name)", "clock", true)
            }
            return ("Blocked", "clock", true)
        }
        if let active = owned.first(where: { $0.status == .inProgress }) {
            return ("Working on \(active.title)", "circle.fill", false)
        }
        if let claim = channel.responsibilities.first(where: {
            $0.ownerID == participantID
        }) {
            return ("Owns \(claim.scope)", "lock.fill", false)
        }
        return ("Connected", "circle.fill", false)
    }

    private static func providerDetail(
        _ participant: CollaborationParticipant?
    ) -> String? {
        guard let participant else { return nil }
        if let provider = participant.provider, let model = participant.modelID {
            return "\(provider) · \(model)"
        }
        return participant.provider
    }

    private static func symbolName(for kind: CollaborationEndpoint.Kind) -> String {
        switch kind {
        case .terminal: "terminal"
        case .chat: "bubble.left.and.bubble.right"
        case .browser: "globe"
        case .surface: "rectangle.on.rectangle"
        case .remote: "network"
        default: "rectangle"
        }
    }

    private static func readableAuthor(_ id: String) -> String {
        if id.hasPrefix("human:") { return "You" }
        return id.split(separator: "/").last.map(String.init) ?? id
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
