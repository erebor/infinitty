import Foundation

struct AgentCapabilityRequest: Equatable {
    var text: String
    var providerOverride: String?
    var modelOverride: String?
    var effortOverride: String?
    var maximumResults: Int

    init(
        text: String,
        providerOverride: String? = nil,
        modelOverride: String? = nil,
        effortOverride: String? = nil,
        maximumResults: Int = 3
    ) {
        self.text = text
        self.providerOverride = providerOverride
        self.modelOverride = modelOverride
        self.effortOverride = effortOverride
        self.maximumResults = maximumResults
    }
}

struct AgentCapabilityCatalog: Equatable {
    struct ProviderEntry: Equatable {
        let provider: InfinittyAIProvider
        let isAvailable: Bool
        let models: [DiscoveredModel]

        init(
            provider: InfinittyAIProvider,
            isAvailable: Bool,
            models: [DiscoveredModel]
        ) {
            self.provider = provider
            self.isAvailable = isAvailable
            self.models = models
        }
    }

    let providers: [ProviderEntry]

    init(providers: [ProviderEntry]) {
        self.providers = providers
    }
}

struct AgentCapabilityCandidate: Equatable {
    let provider: InfinittyAIProvider
    let modelID: String?
    let modelName: String?
    let effort: String?
    let score: Int
    let reasons: [String]

    var chatQuery: String {
        modelID ?? modelName ?? provider.rawValue
    }
}

enum VoiceAgentCapabilitySelectionError: LocalizedError {
    case noVerifiedCandidate(String)

    var errorDescription: String? {
        switch self {
        case .noVerifiedCandidate(let request):
            return "No installed agent or discovered model matches \(request). Refresh provider/model discovery or name an available agent explicitly."
        }
    }
}

enum VoiceAgentCapabilityHandoff {
    static func needsSelection(_ arguments: [String: Any]) -> Bool {
        let agent = (arguments["agent"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // An explicit agent/model query is already the strongest selection
        // signal. A capability describes its work; it must not erase "Opus"
        // and turn the request back into an unrelated catalog search.
        return agent.isEmpty || nonEmpty(arguments["model"] as? String) != nil
    }

    static func resolve(
        arguments: [String: Any], catalog: AgentCapabilityCatalog
    ) throws -> [String: Any] {
        guard needsSelection(arguments) else { return arguments }
        let explicitCapability = nonEmpty(arguments["capability"] as? String)
        let providerOverride = nonEmpty(arguments["provider"] as? String)
        let modelOverride = nonEmpty(arguments["model"] as? String)
        let capability = explicitCapability
            ?? nonEmpty(arguments["work"] as? String)
            ?? "general assistance"
        let rawEffort = nonEmpty(arguments["effort"] as? String)
        // `effort` is optional selection metadata, never task text. Realtime
        // models can occasionally spill a work phrase into an optional string
        // field; that must not veto every otherwise valid installed agent.
        let effort = rawEffort.flatMap(NativeReasoningEffort.concreteValue)
        let candidates = AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(
                text: capability,
                providerOverride: providerOverride,
                modelOverride: modelOverride,
                effortOverride: effort,
                maximumResults: 1),
            in: catalog)
        // Every candidate is already constrained to a live installed provider
        // and, when available, a discovered model. Metadata matches improve
        // ranking, but are not a precondition: ordinary task language should
        // fall back to the best installed provider without interrogating the
        // user for an implementation detail.
        guard let candidate = candidates.first else {
            throw VoiceAgentCapabilitySelectionError.noVerifiedCandidate(capability)
        }

        var resolved = arguments
        let destination = (arguments["destination"] as? String)?.lowercased()
        resolved["agent"] = destination == "terminal"
            ? candidate.provider.rawValue
            : candidate.chatQuery
        if let effort = candidate.effort {
            resolved["effort"] = effort
        } else if rawEffort != nil {
            resolved.removeValue(forKey: "effort")
        }
        resolved["selected_provider"] = candidate.provider.rawValue
        if let modelID = candidate.modelID { resolved["selected_model"] = modelID }
        resolved["selection_reasons"] = candidate.reasons
        return resolved
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum AgentCapabilitySelector {
    static func rankedCandidates(
        for request: AgentCapabilityRequest,
        in catalog: AgentCapabilityCatalog
    ) -> [AgentCapabilityCandidate] {
        guard request.maximumResults > 0 else { return [] }
        let providerOverride: InfinittyAIProvider?
        switch resolvedProviderOverride(request.providerOverride) {
        case .none: providerOverride = nil
        case .provider(let provider): providerOverride = provider
        case .invalid: return []
        }
        let modelOverride = normalizedOptional(request.modelOverride)
        let requestTokens = tokens(in: request.text)
        let requestConcepts = concepts(matching: requestTokens)
        var candidates: [AgentCapabilityCandidate] = []

        for providerEntry in catalog.providers where providerEntry.isAvailable {
            if let providerOverride, providerEntry.provider != providerOverride { continue }

            let models: [DiscoveredModel?]
            if providerEntry.models.isEmpty {
                guard modelOverride == nil else { continue }
                models = [nil]
            } else {
                models = providerEntry.models.map(Optional.some)
            }

            for model in models {
                if let modelOverride,
                   modelMatches(model, override: modelOverride, provider: providerEntry.provider) == false {
                    continue
                }
                guard let effort = resolvedEffort(
                    override: request.effortOverride,
                    requestTokens: requestTokens,
                    model: model)
                else { continue }

                let metadataTokens = model.map(modelTokens) ?? []
                let directMatches = requestTokens.intersection(metadataTokens)
                    .subtracting(stopWords)
                let conceptMatches = requestConcepts.filter { concept in
                    !metadataTokens.isDisjoint(with: conceptTerms[concept] ?? [])
                }
                var score = providerFallbackScore(providerEntry.provider)
                score += directMatches.count * 18
                score += conceptMatches.count * 36
                if model?.isDefault == true { score += 8 }
                if modelOverride != nil { score += 500 }
                if providerOverride != nil { score += 250 }

                var reasons = ["\(providerEntry.provider.displayName) is installed and available."]
                if providerOverride != nil {
                    reasons.append("Matches the explicit provider override.")
                }
                if modelOverride != nil {
                    reasons.append("Matches the explicit model override in the discovered catalog.")
                }
                if !conceptMatches.isEmpty {
                    reasons.append(
                        "Catalog metadata matches \(conceptMatches.sorted().joined(separator: ", ")).")
                } else if !directMatches.isEmpty {
                    reasons.append(
                        "Catalog metadata matches: \(directMatches.sorted().joined(separator: ", ")).")
                }
                if model?.isDefault == true {
                    reasons.append("This is the provider's discovered default model.")
                }
                if let effort = effort.value {
                    reasons.append(effort.reason)
                }

                candidates.append(AgentCapabilityCandidate(
                    provider: providerEntry.provider,
                    modelID: nonEmpty(model?.id),
                    modelName: nonEmpty(model?.name),
                    effort: effort.value?.value,
                    score: score,
                    reasons: reasons))
            }
        }

        return candidates.sorted(by: candidatePrecedes).prefix(request.maximumResults).map { $0 }
    }

    static func rankedCandidates(
        for request: AgentCapabilityRequest,
        availability: [ProviderAvailability] = ProviderDiscovery.availability()
    ) async -> [AgentCapabilityCandidate] {
        let catalog = await liveCatalog(availability: availability)
        return rankedCandidates(for: request, in: catalog)
    }

    static func liveCatalog(
        availability: [ProviderAvailability] = ProviderDiscovery.availability()
    ) async -> AgentCapabilityCatalog {
        var providers: [AgentCapabilityCatalog.ProviderEntry] = []
        for available in availability {
            guard let kind = agentKind(for: available.provider) else { continue }
            guard available.isAvailable else {
                providers.append(.init(
                    provider: available.provider,
                    isAvailable: false,
                    models: []))
                continue
            }
            let models: [DiscoveredModel]
            switch await ModelDiscovery.shared.models(for: kind) {
            case .loaded(let discovered): models = discovered
            case .loading, .failed: models = []
            }
            providers.append(.init(
                provider: available.provider,
                isAvailable: available.isAvailable,
                models: models))
        }
        return AgentCapabilityCatalog(providers: providers)
    }

    private struct EffortSelection {
        struct Value {
            let value: String
            let reason: String
        }

        let value: Value?
    }

    private enum ProviderOverrideResolution {
        case none
        case provider(InfinittyAIProvider)
        case invalid
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "agent", "assistant", "best", "for", "good", "i", "me",
        "need", "of", "please", "the", "to", "use", "want", "with",
    ]

    private static let conceptTerms: [String: Set<String>] = [
        "3D": ["3d", "blender", "geometry", "graphics", "mesh", "render", "rendering",
               "scene", "spatial", "three", "dimensional"],
        "coding": ["code", "coder", "coding", "developer", "development", "engineering",
                   "programming", "software"],
        "design": ["design", "interface", "product", "ui", "ux", "visual"],
        "vision": ["image", "images", "multimodal", "photo", "video", "vision", "visual"],
        "writing": ["copy", "document", "documentation", "prose", "write", "writing"],
    ]

    private static let complexityTerms: Set<String> = [
        "3d", "architecture", "complex", "deep", "difficult", "hard", "reasoning",
        "research", "thorough",
    ]

    private static let speedTerms: Set<String> = [
        "fast", "quick", "quickly", "simple", "small", "speed", "speedy",
    ]

    private static let effortOrder = [
        "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra",
    ]

    private static func resolvedProviderOverride(
        _ rawValue: String?
    ) -> ProviderOverrideResolution {
        guard let rawValue, let value = normalizedOptional(rawValue) else { return .none }
        switch value {
        case "apple", "apple intelligence", "foundation", "on device", "ondevice":
            return .provider(.apple)
        case "codex", "openai": return .provider(.codex)
        case "claude", "anthropic": return .provider(.claude)
        case "opencode", "open code", "oc": return .provider(.opencode)
        case "hermes", "nous": return .provider(.hermes)
        case "amp", "sourcegraph": return .provider(.amp)
        default: return .invalid
        }
    }

    private static func modelMatches(
        _ model: DiscoveredModel?,
        override: String,
        provider: InfinittyAIProvider
    ) -> Bool {
        guard let model else { return false }
        let values = [
            model.id, model.name,
            "\(provider.rawValue) \(model.id)",
            "\(provider.displayName) \(model.name)",
            model.group.map { "\($0) \(model.name)" },
        ].compactMap { $0 }.map(normalized)
        return values.contains(override)
    }

    private static func resolvedEffort(
        override rawOverride: String?,
        requestTokens: Set<String>,
        model: DiscoveredModel?
    ) -> EffortSelection? {
        let supported = model?.efforts.map(normalized).filter { !$0.isEmpty } ?? []
        if let requested = normalizedOptional(rawOverride) {
            guard NativeReasoningEffort.concreteValue(requested) != nil else { return nil }
            if !supported.isEmpty, !supported.contains(requested) { return nil }
            return EffortSelection(value: .init(
                value: requested,
                reason: "Uses the explicit \(requested) reasoning-effort override."))
        }

        let target: String?
        if !requestTokens.isDisjoint(with: speedTerms) {
            target = "low"
        } else if !requestTokens.isDisjoint(with: complexityTerms) {
            target = "high"
        } else {
            target = nil
        }
        if let target, let selected = closestEffort(to: target, supported: supported) {
            return EffortSelection(value: .init(
                value: selected,
                reason: "Selects \(selected) from the model's advertised efforts for this request."))
        }
        if let defaultEffort = model?.defaultEffort.map(normalized),
           supported.isEmpty || supported.contains(defaultEffort) {
            return EffortSelection(value: .init(
                value: defaultEffort,
                reason: "Uses the provider's discovered default reasoning effort."))
        }
        return EffortSelection(value: nil)
    }

    private static func closestEffort(to target: String, supported: [String]) -> String? {
        guard let targetIndex = effortOrder.firstIndex(of: target) else { return nil }
        let ranked = supported.enumerated().compactMap { offset, value -> (Int, Int, String)? in
            guard let index = effortOrder.firstIndex(of: value) else { return nil }
            return (abs(index - targetIndex), offset, value)
        }
        return ranked.min { lhs, rhs in
            lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
        }?.2
    }

    private static func modelTokens(_ model: DiscoveredModel) -> Set<String> {
        tokens(in: [model.id, model.name, model.description, model.group]
            .compactMap { $0 }.joined(separator: " "))
    }

    private static func concepts(matching tokens: Set<String>) -> Set<String> {
        Set(conceptTerms.compactMap { name, terms in
            matchesConcept(name, terms: terms, tokens: tokens) ? name : nil
        })
    }

    private static func matchesConcept(
        _ name: String,
        terms: Set<String>,
        tokens: Set<String>
    ) -> Bool {
        guard name == "3D" else { return !tokens.isDisjoint(with: terms) }
        if tokens.contains("3d") { return true }
        if tokens.contains("three"), tokens.contains("dimensional") { return true }
        let domainTerms = terms.subtracting(["3d", "three", "dimensional"])
        return !tokens.isDisjoint(with: domainTerms)
    }

    private static func tokens(in value: String) -> Set<String> {
        let folded = value.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX"))
        let scalars = folded.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return Set(String(scalars).split { $0.isWhitespace }.map(String.init))
    }

    private static func normalizedOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = normalized(value)
        return normalized.isEmpty ? nil : normalized
    }

    private static func normalized(_ value: String) -> String {
        let folded = value.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX"))
        let scalars = folded.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(scalars).split { $0.isWhitespace }.joined(separator: " ")
    }

    private static func providerFallbackScore(_ provider: InfinittyAIProvider) -> Int {
        switch provider {
        case .claude: return 60
        case .codex: return 50
        case .opencode: return 40
        case .hermes: return 30
        case .amp: return 20
        case .apple: return 10
        }
    }

    private static func candidatePrecedes(
        _ lhs: AgentCapabilityCandidate,
        _ rhs: AgentCapabilityCandidate
    ) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        if lhs.provider.rawValue != rhs.provider.rawValue {
            return lhs.provider.rawValue < rhs.provider.rawValue
        }
        return (lhs.modelID ?? "") < (rhs.modelID ?? "")
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func agentKind(
        for provider: InfinittyAIProvider
    ) -> PetAssistant.AgentChoice.Kind? {
        switch provider {
        case .claude: return .claude
        case .codex: return .codex
        case .opencode: return .opencode
        case .hermes: return .hermes
        case .amp: return .amp
        case .apple: return nil
        }
    }
}
