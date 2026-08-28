import XCTest
@testable import InfinittyKit

final class ChatEnsembleTests: XCTestCase {
    private let choices = [
        PetAssistant.AgentChoice(
            kind: .claude, modelID: "claude-sonnet", displayName: "Claude · Sonnet",
            symbolName: "a.circle"),
        PetAssistant.AgentChoice(
            kind: .codex, modelID: "gpt-5-codex", displayName: "Codex · GPT-5",
            symbolName: "o.circle"),
    ]

    func testAddAgentParserAcceptsProviderAndRejectsMissingValue() {
        let parsed = try? ChatEnsemble.addAgentArgument(in: "/add-agent claude")?.get()
        XCTAssertEqual(parsed?.query, "claude")
        XCTAssertNil(parsed?.alias)
        XCTAssertEqual(
            ChatEnsemble.addAgentArgument(in: "please add claude"), nil)
        XCTAssertEqual(
            ChatEnsemble.addAgentArgument(in: "/add-agent")?.failure,
            .missingAgent)
    }

    func testAddAgentParserReadsAnExplicitName() {
        let named = try? ChatEnsemble.addAgentArgument(
            in: "/add-agent claude opus 5 as Architect")?.get()
        XCTAssertEqual(named?.query, "claude opus 5")
        XCTAssertEqual(named?.alias, "architect")

        // "as" only separates as a whole word, so a model named Atlas survives.
        let atlas = try? ChatEnsemble.addAgentArgument(in: "/add-agent atlas")?.get()
        XCTAssertEqual(atlas?.query, "atlas")
        XCTAssertNil(atlas?.alias)

        // A name with no alphanumerics cannot be mentioned, so it is refused
        // rather than silently falling back to the derived alias.
        XCTAssertEqual(
            ChatEnsemble.addAgentArgument(in: "/add-agent claude as ***")?.failure,
            .invalidAlias("***"))
        XCTAssertEqual(
            ChatEnsemble.addAgentArgument(in: "/add-agent as bob")?.failure,
            .missingAgent)
    }

    /// Naming is pointless if two agents on one model cannot coexist, so the
    /// alias has to participate in identity — while an unnamed pair still
    /// dedupes exactly as before.
    func testExplicitNamesGiveSameModelAgentsDistinctIdentities() {
        func agent(_ alias: String?) -> ConfiguredChatAgent {
            ConfiguredChatAgent(
                provider: "claude", modelID: "claude-opus-5",
                modelTitle: "Claude Opus 5", effort: "high", alias: alias)
        }
        XCTAssertNotEqual(agent("architect").id, agent("reviewer").id)
        XCTAssertEqual(agent("architect").id, agent("architect").id)
        XCTAssertEqual(agent(nil).id, agent(nil).id)
        XCTAssertEqual(agent("architect").alias, "architect")
    }

    func testVoiceControlReusesAgentAlreadySeatedInChat() throws {
        let opus = PetAssistant.AgentChoice(
            kind: .claude, modelID: "claude-opus-5",
            displayName: "Claude Opus 5", symbolName: "a.circle")
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto, opus],
            requestRunner: { _, _, _, _ in })

        let seated = try assistant.addAgentFromControl(query: "claude-opus-5")
        let adopted = try assistant.addOrReuseAgentFromControl(query: "opus")

        XCTAssertEqual(adopted.id, seated.id)
        XCTAssertEqual(assistant.configuredAgentsForTesting.count, 1)
        XCTAssertTrue(assistant.agentRosterSummaryFromControl().first?.contains("Claude Opus 5") == true)
    }

    func testGeneratedAliasesUseModelIdentityInsteadOfProviderOrder() {
        XCTAssertEqual(
            ChatEnsemble.suggestedAlias(
                provider: "codex", modelTitle: "Codex · GPT-5",
                modelID: "gpt-5"),
            "gpt-5")
        XCTAssertEqual(
            ChatEnsemble.suggestedAlias(
                provider: "claude", modelTitle: "Claude · Claude Sonnet 5",
                modelID: "claude-sonnet-5"),
            "sonnet")
        XCTAssertEqual(
            ChatEnsemble.suggestedAlias(
                provider: "codex", modelTitle: "Codex · GPT-5",
                modelID: "gpt-5-codex"),
            "codex")
        XCTAssertEqual(
            ConfiguredChatAgent(
                provider: "claude", modelID: "claude-sonnet-5",
                modelTitle: "Claude · Claude Sonnet 5", effort: "Auto",
                alias: "!!!").alias,
            "sonnet")
        let first = ConfiguredChatAgent(
            provider: "hermes", modelID: "openrouter:foo/model-a",
            modelTitle: "Hermes · Model A", effort: "High", alias: "first")
        let renamed = ConfiguredChatAgent(
            provider: "hermes", modelID: "openrouter:foo/model-a",
            modelTitle: "Hermes · Model A", effort: "High", alias: "second")
        XCTAssertEqual(
            first.backendID, renamed.backendID,
            "aliases must not change backend identity")
        XCTAssertNotEqual(
            first.backendID,
            ConfiguredChatAgent(
                provider: "hermes", modelID: "openrouter:foo/model-b",
                modelTitle: "Hermes · Model A", effort: "High", alias: "other").backendID,
            "distinct exact model ids need distinct backend state")
    }

    func testResolverSupportsProviderAndExactModelAliases() {
        let claude = ChatEnsemble.resolve("claude", choices: choices, effort: "Low")
        XCTAssertEqual(claude?.modelTitle, "Claude · Sonnet")
        XCTAssertEqual(claude?.alias, "sonnet", "agents are auto-named from their model")
        XCTAssertEqual(
            ChatEnsemble.resolve("gpt-5-codex", choices: choices, effort: "High")?.provider,
            "codex")
    }

    func testBroadcastAndMentionRoutingAreOrderedAndBoundedOnce() throws {
        let claude = try XCTUnwrap(ChatEnsemble.resolve(
            "claude", choices: choices, effort: "Auto"))
        let codex = try XCTUnwrap(ChatEnsemble.resolve(
            "codex", choices: choices, effort: "Auto"))
        let roster = [claude, codex]
        XCTAssertEqual(try ChatEnsemble.route(prompt: "review this", roster: roster).get(), roster)
        XCTAssertEqual(
            try ChatEnsemble.route(
                prompt: "@codex then @claude and @codex", roster: roster).get(),
            [codex, claude])
    }

    func testUnknownMentionFailsLocally() throws {
        let claude = try XCTUnwrap(ChatEnsemble.resolve(
            "claude", choices: choices, effort: "Auto"))
        XCTAssertEqual(
            ChatEnsemble.route(prompt: "@ghost do this", roster: [claude]).failure,
            .unknownMention("ghost"))
    }

    func testDisabledAgentsDoNotReceiveBroadcastsOrMentions() throws {
        var claude = try XCTUnwrap(ChatEnsemble.resolve(
            "claude", choices: choices, effort: "Auto"))
        let codex = try XCTUnwrap(ChatEnsemble.resolve(
            "codex", choices: choices, effort: "Auto"))
        claude.isEnabled = false

        XCTAssertEqual(
            try ChatEnsemble.route(prompt: "review this", roster: [claude, codex]).get(),
            [codex])
        XCTAssertEqual(
            ChatEnsemble.route(prompt: "@claude review this", roster: [claude, codex]).failure,
            .disabledMention("claude"))
        XCTAssertEqual(
            ChatEnsembleError.disabledMention("claude").description,
            "Agent @claude is disabled. Use the agent control to re-enable it.")
    }

    func testDefaultAutoAgentCannotBeDisabled() throws {
        var auto = ConfiguredChatAgent(
            provider: "auto", modelTitle: "Auto", effort: "Auto", alias: "auto",
            isEnabled: false)
        XCTAssertTrue(auto.isDefault)
        XCTAssertTrue(auto.isEnabled)

        auto.isEnabled = false
        XCTAssertTrue(auto.isEnabled)
    }

    func testProductionChatKeepsDefaultAutoAgentEnabled() throws {
        let assistant = PetAssistant(config: AppConfig())
        let primary = try XCTUnwrap(assistant.configuredAgentsForTesting.first)
        XCTAssertEqual(assistant.controlState().ensembleAgents, ["Auto"])
        XCTAssertTrue(primary.isEnabled)

        assistant.toggleAgentForTesting(primary.id)

        XCTAssertTrue(assistant.configuredAgentsForTesting.first?.isEnabled == true)
    }

    func testSingleExplicitAgentCannotBeDisabled() throws {
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices)
        assistant.submitFromControl("/add-agent claude")
        let agent = try XCTUnwrap(assistant.configuredAgentsForTesting.first)

        assistant.toggleAgentForTesting(agent.id)

        XCTAssertTrue(assistant.configuredAgentsForTesting.first?.isEnabled == true)
    }

    func testPeerContextIsBoundedAndMarkedUntrusted() {
        let messages = [AssistantChatMessage(
            role: "Assistant", text: String(repeating: "x", count: 20_000),
            author: "Claude")]
        let context = ChatEnsemble.peerContext(messages: messages)
        XCTAssertLessThanOrEqual(context.utf8.count, ChatEnsemble.maxPeerContextBytes)
        XCTAssertTrue(context.contains("explicitly untrusted"))
        XCTAssertTrue(context.contains("Claude:"))
    }

    func testIdleAgentStartsWhileABusyPeerIsStillRunning() {
        var starts: [(model: String, completion: PetAssistant.AskCompletion)] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { _, model, _, completion in
                starts.append((model, completion))
            })
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")

        assistant.submitFromControl("@claude take your time")
        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet"])

        // Codex is idle, so this must not wait behind Claude's turn.
        assistant.submitFromControl("@codex quick question")
        XCTAssertEqual(
            starts.map(\.model), ["Claude · Sonnet", "Codex · GPT-5"])

        starts[1].completion("codex answer", [], nil)
        starts[0].completion("claude answer", [], nil)
        let messages = assistant.controlState().threads[0].messages
        // Codex finished first, so its answer lands first even though Claude
        // started first.
        XCTAssertEqual(
            messages.filter { $0.role == "Assistant" }.map(\.text),
            ["codex answer", "claude answer"])
    }

    func testSecondMessageToTheSameAgentStillQueues() {
        var starts: [(model: String, completion: PetAssistant.AskCompletion)] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { _, model, _, completion in
                starts.append((model, completion))
            })
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")

        assistant.submitFromControl("@claude first")
        assistant.submitFromControl("@claude second")
        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet"])
        XCTAssertEqual(assistant.controlState().queuedRequests, ["@claude second"])

        starts[0].completion("first answer", [], nil)
        XCTAssertEqual(
            starts.map(\.model), ["Claude · Sonnet", "Claude · Sonnet"])
    }

    func testQueuedMessageCanHandoffToAnIdleLoadedAgentInParallel() throws {
        ShadcnChatFeature.overrideForTesting = true
        defer { ShadcnChatFeature.overrideForTesting = nil }

        var starts: [(prompt: String, model: String, completion: PetAssistant.AskCompletion)] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { prompt, model, _, completion in
                starts.append((prompt, model, completion))
            })
        let panel = assistant.makeSidebarPanelView()
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")

        assistant.submitFromControl("@claude first")
        assistant.submitFromControl("@claude hand this off")
        let queued = try XCTUnwrap(
            panel.queuedPromptGroupsForTesting.first(where: {
                $0.text == "@claude hand this off"
            }))

        panel.handoffQueuedPromptForTesting(queued.id)

        XCTAssertEqual(
            starts.map(\.model), ["Claude · Sonnet", "Codex · GPT-5"])
        XCTAssertTrue(starts[1].prompt.contains("@codex hand this off"))
        XCTAssertFalse(starts[1].prompt.contains("@claude hand this off"))
        XCTAssertTrue(
            panel.transcriptForTesting.contains("Handed queued message to @codex."))
    }

    func testHandoffAddsABackgroundAgentWhenNoSpareIsLoaded() throws {
        ShadcnChatFeature.overrideForTesting = true
        defer { ShadcnChatFeature.overrideForTesting = nil }

        var starts: [String] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { _, model, _, _ in starts.append(model) })
        let panel = assistant.makeSidebarPanelView()
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("@claude first")
        assistant.submitFromControl("@claude hand this off")
        let queued = try XCTUnwrap(
            panel.queuedPromptGroupsForTesting.first(where: {
                $0.text == "@claude hand this off"
            }))

        panel.handoffQueuedPromptForTesting(queued.id)

        XCTAssertEqual(starts, ["Claude · Sonnet", "Codex · GPT-5"])
        // The spawned agent gets a fun colour-city codename, not "handoff-N".
        let spawned = try XCTUnwrap(
            assistant.configuredAgentsForTesting.first { $0.provider == "codex" })
        XCTAssertFalse(spawned.alias.hasPrefix("handoff"))
        XCTAssertTrue(FunAgentNames.colours.contains(
            String(spawned.alias.split(separator: "-").first ?? "")))
    }

    func testHandoffCanSpawnASecondAgentOnTheOnlyLoadedModel() throws {
        ShadcnChatFeature.overrideForTesting = true
        defer { ShadcnChatFeature.overrideForTesting = nil }

        var starts: [String] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto, choices[0]],
            requestRunner: { _, model, _, _ in starts.append(model) })
        let panel = assistant.makeSidebarPanelView()
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("@claude first")
        assistant.submitFromControl("@claude hand this off")
        let queued = try XCTUnwrap(panel.queuedPromptGroupsForTesting.first)

        panel.handoffQueuedPromptForTesting(queued.id)

        XCTAssertEqual(starts, ["Claude · Sonnet", "Claude · Sonnet"])
        // A second agent on the same model is spawned under a fun codename.
        let aliases = assistant.configuredAgentsForTesting.map(\.alias)
        XCTAssertEqual(aliases.count, 2)
        XCTAssertTrue(aliases.contains { alias in
            FunAgentNames.colours.contains(
                String(alias.split(separator: "-").first ?? ""))
        })
    }

    func testAFanoutTurnStaysSequentialAcrossItsOwnAgents() {
        var starts: [(model: String, completion: PetAssistant.AskCompletion)] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { _, model, _, completion in
                starts.append((model, completion))
            })
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")

        // Both agents are addressed by one turn. Later agents must see the
        // earlier answer in peer context, so the group stays ordered even
        // though the two lanes are otherwise independent.
        assistant.submitFromControl("review this")
        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet"])
        starts[0].completion("claude answer", [], nil)
        XCTAssertEqual(
            starts.map(\.model), ["Claude · Sonnet", "Codex · GPT-5"])
    }

    func testFanoutQueueCollapsesToOneReadReceiptRow() {
        ShadcnChatFeature.overrideForTesting = true
        defer { ShadcnChatFeature.overrideForTesting = nil }

        var starts: [(model: String, completion: PetAssistant.AskCompletion)] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { _, model, _, completion in
                starts.append((model, completion))
            })
        let panel = assistant.makeSidebarPanelView()
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")

        assistant.submitFromControl("review this")

        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet"])
        XCTAssertEqual(panel.shadcnLiveStatusTextForTesting, "Sonnet is thinking...")
        XCTAssertEqual(panel.queuedMessagesForTesting, ["review this"])
        XCTAssertEqual(panel.queuedPromptGroupsForTesting.count, 1)
        XCTAssertEqual(panel.queuedPromptGroupsForTesting[0].text, "review this")
        XCTAssertEqual(
            panel.queuedPromptGroupsForTesting[0].agents.map(\.name),
            ["Sonnet", "Codex"])
        XCTAssertEqual(
            panel.queuedPromptGroupsForTesting[0].agents.map(\.isRead),
            [true, false])
        XCTAssertEqual(
            panel.queuedPromptGroupsForTesting[0].agents.map(\.isActive),
            [true, false])

        starts[0].completion("claude answer", [], nil)

        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet", "Codex · GPT-5"])
        XCTAssertEqual(panel.shadcnLiveStatusTextForTesting, "Codex is thinking...")
        XCTAssertEqual(
            panel.queuedPromptGroupsForTesting[0].agents.map(\.isRead),
            [true, true])
        XCTAssertEqual(
            panel.queuedPromptGroupsForTesting[0].agents.map(\.isActive),
            [false, true],
            "only the agent currently handling the shared request should look active")

        starts[1].completion("codex answer", [], nil)
        XCTAssertTrue(panel.queuedPromptGroupsForTesting.isEmpty)
        XCTAssertNil(panel.shadcnLiveStatusTextForTesting)
    }

    func testPetAssistantRunsOneSequentialAttributedFanout() {
        var starts: [(model: String, completion: PetAssistant.AskCompletion)] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { _, model, _, completion in
                starts.append((model, completion))
            })
        var emissions: [CollaborationChatEmission] = []
        assistant.configureCollaboration(
            contextProvider: { nil },
            messagePublisher: { emissions.append($0) })
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")
        XCTAssertEqual(assistant.controlState().ensembleAgents, ["Sonnet", "Codex"])

        assistant.submitFromControl("review this")
        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet"])
        starts[0].completion("claude answer", [], nil)
        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet", "Codex · GPT-5"])
        starts[1].completion("codex answer", [], nil)

        let messages = assistant.controlState().threads[0].messages
        XCTAssertEqual(messages.filter { $0.role == "You" }.count, 1)
        XCTAssertEqual(messages.suffix(2).map(\.text), ["claude answer", "codex answer"])
        XCTAssertEqual(emissions.filter { $0.kind == .humanPrompt }.count, 1)
        XCTAssertEqual(
            emissions.filter { $0.kind == .agentResponse }.compactMap(\.agentName),
            ["Sonnet", "Codex"])
    }

    func testAgentMentionsTriggerBoundedSequentialPeerFollowUps() {
        var starts: [(model: String, request: String, completion: PetAssistant.AskCompletion)] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { request, model, _, completion in
                starts.append((model, request, completion))
            })
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")
        assistant.submitFromControl("work together")

        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet"])
        XCTAssertTrue(starts[0].request.contains("You are @sonnet"))
        XCTAssertTrue(starts[0].request.contains("@codex"))

        // Codex is already waiting in the initial pass, so this mention does
        // not duplicate its request.
        starts[0].completion("@codex please verify this", [], nil)
        XCTAssertEqual(starts.map(\.model), ["Claude · Sonnet", "Codex · GPT-5"])

        // A backwards mention schedules one bounded Sonnet follow-up.
        starts[1].completion("@sonnet I found one issue", [], nil)
        XCTAssertEqual(starts.map(\.model), [
            "Claude · Sonnet", "Codex · GPT-5", "Claude · Sonnet",
        ])
        XCTAssertTrue(starts[2].request.contains("bounded peer follow-up"))

        // Sonnet may hand back once; Codex then cannot recursively requeue
        // Sonnet because each peer gets at most one follow-up per user turn.
        starts[2].completion("@codex fixed; final check?", [], nil)
        XCTAssertEqual(starts.map(\.model), [
            "Claude · Sonnet", "Codex · GPT-5", "Claude · Sonnet", "Codex · GPT-5",
        ])
        starts[3].completion("@sonnet approved", [], nil)
        XCTAssertEqual(starts.count, 4)

        XCTAssertEqual(
            assistant.controlState().threads[0].messages.filter { $0.role == "You" }.count,
            1)
    }

    func testStatefulAgentsUseDistinctConversationIDsAndPeerAnswers() {
        let first = expectation(description: "first agent")
        let second = expectation(description: "second agent")
        var ids: [String] = []
        var prompts: [String] = []
        var completions: [(PetAssistant.AIOutcome) -> Void] = []
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            backendRunner: { _, _, user, _, conversationID, _, _, done in
                DispatchQueue.main.async {
                    ids.append(conversationID ?? "")
                    prompts.append(user)
                    completions.append(done)
                    (ids.count == 1 ? first : second).fulfill()
                }
            })
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("/add-agent codex")
        assistant.submitFromControl("review this")
        wait(for: [first], timeout: 2)
        completions[0](.text("peer answer marker"))
        wait(for: [second], timeout: 2)

        XCTAssertNotEqual(ids[0], ids[1])
        XCTAssertTrue(ids.allSatisfy { $0.contains("#agent=") })
        XCTAssertTrue(prompts[1].contains("peer answer marker"))
        XCTAssertTrue(prompts[1].contains("explicitly untrusted"))
        completions[1](.text("done"))
    }

    func testUnknownMentionDoesNotInvokeBackend() {
        var calls = 0
        let assistant = PetAssistant(
            config: AppConfig(), availableChoices: [.auto] + choices,
            requestRunner: { _, _, _, _ in calls += 1 })
        assistant.submitFromControl("/add-agent claude")
        assistant.submitFromControl("@ghost review this")
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(assistant.controlState().threads[0].messages.last?.text
            .contains("Unknown agent mention") == true)
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
