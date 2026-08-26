import XCTest

@testable import InfinittyKit

final class AgentCapabilitySelectorTests: XCTestCase {
    func testNaturalCapabilityRequestRanksMatchingDiscoveredMetadata() {
        let catalog = AgentCapabilityCatalog(providers: [
            provider(.claude, models: [
                model(
                    "general-default", name: "General Default",
                    description: "A general purpose assistant.", isDefault: true,
                    efforts: ["low", "medium", "high"], defaultEffort: "medium"),
                model(
                    "spatial-coder", name: "Spatial Coder",
                    description: "Software engineering for 3D graphics, meshes, and rendering.",
                    efforts: ["low", "medium", "high"], defaultEffort: "medium"),
            ]),
        ])

        let candidates = AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(text: "a good coding agent for 3D"),
            in: catalog)

        XCTAssertEqual(candidates.first?.modelID, "spatial-coder")
        XCTAssertEqual(candidates.first?.effort, "high")
        XCTAssertTrue(candidates.first?.reasons.contains {
            $0.contains("3D") && $0.contains("coding")
        } == true)
    }

    func testUnavailableProviderIsNotReturnedEvenWhenItsModelMatchesBetter() {
        let catalog = AgentCapabilityCatalog(providers: [
            provider(.claude, available: false, models: [
                model("perfect", description: "3D coding, geometry, meshes, and rendering."),
            ]),
            provider(.codex, models: [
                model("available", description: "Software development and graphics."),
            ]),
        ])

        let candidates = AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(text: "coding for 3D"),
            in: catalog)

        XCTAssertEqual(candidates.map(\.provider), [.codex])
        XCTAssertEqual(candidates.first?.modelID, "available")
    }

    func testExplicitProviderModelAndEffortOverridesAreHonored() {
        let catalog = AgentCapabilityCatalog(providers: [
            provider(.claude, models: [model("shared", name: "Shared")]),
            provider(.codex, models: [
                model("first", name: "First", efforts: ["low", "high"]),
                model("chosen-id", name: "Chosen Model", efforts: ["low", "high"]),
            ]),
        ])

        let candidates = AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(
                text: "do the task",
                providerOverride: "OpenAI",
                modelOverride: "Chosen Model",
                effortOverride: "HIGH"),
            in: catalog)

        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.provider, .codex)
        XCTAssertEqual(candidates.first?.modelID, "chosen-id")
        XCTAssertEqual(candidates.first?.effort, "high")
        XCTAssertTrue(candidates.first?.reasons.contains {
            $0.contains("explicit model override")
        } == true)
    }

    func testUnknownOverridesReturnNoCandidateWithoutFabricatingAModel() {
        let catalog = AgentCapabilityCatalog(providers: [
            provider(.codex, models: [model("known-model")]),
        ])

        XCTAssertTrue(AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(text: "code", providerOverride: "unknown-provider"),
            in: catalog).isEmpty)
        XCTAssertTrue(AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(text: "code", modelOverride: "unknown-model"),
            in: catalog).isEmpty)
        XCTAssertTrue(AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(
                text: "code", modelOverride: "known-model", effortOverride: "unsupported"),
            in: catalog).isEmpty)
    }

    func testExplicitEffortMustBeAdvertisedWhenCatalogProvidesEfforts() {
        let catalog = AgentCapabilityCatalog(providers: [
            provider(.codex, models: [
                model("bounded", efforts: ["low", "medium", "high"]),
            ]),
        ])

        let candidates = AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(text: "code", effortOverride: "max"),
            in: catalog)

        XCTAssertTrue(candidates.isEmpty)
    }

    func testAvailableProviderWithoutDiscoveredModelsReturnsProviderDefaultCandidate() {
        let catalog = AgentCapabilityCatalog(providers: [
            provider(.hermes, models: []),
        ])

        let candidates = AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(text: "help with code"),
            in: catalog)

        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.provider, .hermes)
        XCTAssertNil(candidates.first?.modelID)
        XCTAssertNil(candidates.first?.modelName)
    }

    func testRankingIsStableAcrossCatalogOrderingAndHonorsLimit() {
        let firstCatalog = AgentCapabilityCatalog(providers: [
            provider(.codex, models: [model("zeta"), model("alpha")]),
        ])
        let secondCatalog = AgentCapabilityCatalog(providers: [
            provider(.codex, models: [model("alpha"), model("zeta")]),
        ])
        let request = AgentCapabilityRequest(text: "general help", maximumResults: 1)

        let first = AgentCapabilitySelector.rankedCandidates(for: request, in: firstCatalog)
        let second = AgentCapabilitySelector.rankedCandidates(for: request, in: secondCatalog)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.map(\.modelID), ["alpha"])
    }

    func testNoAvailableProvidersReturnsNoCandidate() {
        let catalog = AgentCapabilityCatalog(providers: [
            provider(.codex, available: false, models: [model("known")]),
        ])

        XCTAssertTrue(AgentCapabilitySelector.rankedCandidates(
            for: AgentCapabilityRequest(text: "coding"), in: catalog).isEmpty)
    }

    private func provider(
        _ provider: InfinittyAIProvider,
        available: Bool = true,
        models: [DiscoveredModel]
    ) -> AgentCapabilityCatalog.ProviderEntry {
        .init(provider: provider, isAvailable: available, models: models)
    }

    private func model(
        _ id: String,
        name: String? = nil,
        description: String? = nil,
        isDefault: Bool = false,
        efforts: [String] = [],
        defaultEffort: String? = nil
    ) -> DiscoveredModel {
        DiscoveredModel(
            id: id,
            name: name ?? id,
            description: description,
            isDefault: isDefault,
            efforts: efforts,
            defaultEffort: defaultEffort,
            group: nil)
    }
}
