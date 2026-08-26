import BlobatarSwiftUI
import XCTest

@testable import InfinittyKit

final class TitermAgentAvatarTests: XCTestCase {
    private func character(for name: String) -> BlobatarModel {
        BlobatarGenerator.generate(
            .init(seed: TitermAgentAvatar.seed(for: name), size: 24, backdrop: .circle))
    }

    // MARK: Seed

    func testSeedIgnoresCaseAndSurroundingWhitespace() {
        let expected = TitermAgentAvatar.seed(for: "Claude")
        for spelling in ["claude", "CLAUDE", " Claude ", "\tclaude\n"] {
            XCTAssertEqual(
                TitermAgentAvatar.seed(for: spelling), expected,
                "\(spelling.debugDescription) should keep Claude's face")
        }
    }

    func testBlankNameFallsBackToOneStableSeed() {
        XCTAssertEqual(TitermAgentAvatar.seed(for: ""), "agent")
        XCTAssertEqual(TitermAgentAvatar.seed(for: "   "), "agent")
    }

    func testSeedKeepsTheNameItselfDistinct() {
        XCTAssertNotEqual(
            TitermAgentAvatar.seed(for: "amber-lisbon"),
            TitermAgentAvatar.seed(for: "amber-cairo"))
    }

    // MARK: Characters

    /// The claim the avatar makes to the user: two agents on one roster are
    /// told apart by their faces. `FunAgentNames` is the worst realistic case,
    /// since every auto-named agent shares the colour-city shape.
    func testAutoNamedAgentsGetDistinctCharacters() {
        let names = (0..<24).map(FunAgentNames.name(at:))
        XCTAssertEqual(
            Set(names).count, names.count,
            "precondition: the sampled auto-names are themselves distinct")

        let layouts = Set(names.map { character(for: $0).layout })
        XCTAssertEqual(
            layouts.count, names.count,
            "every auto-named agent should draw a different character")
    }

    func testNamedProvidersGetDistinctCharacters() {
        let names = ["Claude", "Codex", "Gemini", "Amp", "Auto", "Chat 1", "Files"]
        let layouts = Set(names.map { character(for: $0).layout })
        XCTAssertEqual(layouts.count, names.count)
    }

    func testTheSameAgentDrawsTheSameCharacterEverySurface() {
        // The roster chip, a transcript byline and a read receipt all build
        // their own view; only the shared seed keeps them the same agent.
        XCTAssertEqual(character(for: "amber-lisbon"), character(for: "Amber-Lisbon"))
    }

    // MARK: Activity

    /// BlobatarKit keeps a `TimelineView` running for any held pose carrying a
    /// `rock` or `shake` amplitude, even under `.hover`. Only a live turn is
    /// allowed to cost that; a dozing receipt or a switched-off roster chip
    /// must settle to a static frame.
    func testOnlyAWorkingAgentHoldsAnAnimatedPose() {
        for activity in [
            TitermAgentAvatar.Activity.idle, .waiting, .resting,
        ] {
            let pose = (activity.expression ?? .idle).pose
            XCTAssertEqual(pose.rock, 0, "\(activity) should not rock forever")
            XCTAssertEqual(pose.shake, 0, "\(activity) should not shake forever")
        }

        let working = (TitermAgentAvatar.Activity.working.expression ?? .idle).pose
        XCTAssertNotEqual(
            working.rock, 0,
            "a live turn should visibly move, which is what earns its timeline")
    }

    func testActivityPicksItsMotionBudget() {
        XCTAssertEqual(TitermAgentAvatar.Activity.working.animation, .always)
        XCTAssertEqual(TitermAgentAvatar.Activity.idle.animation, .hover)
        XCTAssertEqual(TitermAgentAvatar.Activity.waiting.animation, .hover)
        XCTAssertEqual(
            TitermAgentAvatar.Activity.resting.animation, BlobatarAnimation.none,
            "a switched-off agent should not even wake on hover")
    }

    func testParkedAgentStatusAnimatesOnlyWhileWorkIsActive() {
        XCTAssertEqual(VoiceAgentDockStatus.starting.avatarActivity, .waiting)
        XCTAssertEqual(VoiceAgentDockStatus.running.avatarActivity, .working)
        XCTAssertEqual(VoiceAgentDockStatus.done.avatarActivity, .resting)
        XCTAssertEqual(VoiceAgentDockStatus.failed.avatarActivity, .resting)
        XCTAssertEqual(VoiceAgentDockStatus.stopped.avatarActivity, .resting)
        XCTAssertEqual(VoiceAgentDockStatus.running.avatarActivity.animation, .always)
    }

    func testParkedAgentDockIsAnchoredToTheLeftAndExpandsRight() {
        let screen = NSRect(x: -900, y: 30, width: 1440, height: 900)
        let origin = VoiceAgentDockLayout.panelOrigin(in: screen)
        XCTAssertEqual(origin.x, screen.minX + 12)
        XCTAssertEqual(origin.y, screen.maxY - 712)

        let panel = NSRect(origin: origin, size: VoiceAgentDockLayout.panelSize)
        let first = VoiceAgentDockLayout.iconCenter(in: panel, reversedIndex: 0)
        let second = VoiceAgentDockLayout.iconCenter(in: panel, reversedIndex: 1)
        XCTAssertEqual(first.x, panel.minX + 41)
        XCTAssertEqual(first.y - second.y, 56)

        let expanded = VoiceAgentDockLayout.expandedHitRect(
            in: panel,
            iconCenter: first,
            reversedIndex: 0)
        XCTAssertEqual(expanded.minX, panel.minX + 18)
        XCTAssertGreaterThan(expanded.maxX, first.x)
        XCTAssertLessThanOrEqual(expanded.maxX, panel.maxX)
    }

    func testParkedAgentDockFitsEightAgentsOnAShortDisplay() {
        let screen = NSRect(x: 0, y: 23, width: 900, height: 560)
        let size = VoiceAgentDockLayout.panelSize(in: screen)
        let panel = NSRect(
            origin: VoiceAgentDockLayout.panelOrigin(in: screen),
            size: size)
        XCTAssertGreaterThanOrEqual(panel.minY, screen.minY)
        XCTAssertLessThanOrEqual(panel.maxY, screen.maxY)

        let last = VoiceAgentDockLayout.iconCenter(in: panel, reversedIndex: 7)
        let card = VoiceAgentDockLayout.expandedHitRect(
            in: panel, iconCenter: last, reversedIndex: 7)
        XCTAssertGreaterThanOrEqual(card.minY, panel.minY)
        XCTAssertLessThanOrEqual(card.maxY, panel.maxY)
    }

    @MainActor
    func testActiveAgentOverflowPagesWithoutOffPanelHitTargets() {
        let store = VoiceAgentDockStore()
        let ids = (0..<12).map { index in
            store.park(agentName: "Agent \(index)", task: "Task \(index)")
        }
        let height: CGFloat = 536

        XCTAssertEqual(store.pageCount(panelHeight: height), 2)
        XCTAssertEqual(store.visibleItems(panelHeight: height).count, 7)
        XCTAssertEqual(store.visibleItems(panelHeight: height).first?.id, ids.last)
        store.nextPage(panelHeight: height)
        XCTAssertEqual(store.visibleItems(panelHeight: height).count, 5)
        XCTAssertEqual(store.visibleItems(panelHeight: height).last?.id, ids.first)

        let panel = NSRect(x: 0, y: 0, width: 410, height: height)
        for index in store.visibleItems(panelHeight: height).indices {
            let center = VoiceAgentDockLayout.iconCenter(
                in: panel, reversedIndex: index)
            XCTAssertTrue(panel.contains(center))
        }
        let controls = VoiceAgentDockLayout.pageControlsHitRect(
            in: panel,
            reversedIndex: store.visibleItems(panelHeight: height).count)
        XCTAssertTrue(panel.contains(controls))
        XCTAssertGreaterThan(controls.width, VoiceAgentDockLayout.avatarSize)
        XCTAssertFalse(VoiceAgentDockLayout.shouldIgnoreMouseEvents(
            at: CGPoint(x: controls.midX, y: controls.midY),
            iconCenters: [], pageControlsRect: controls, expandedCardRect: nil))
        XCTAssertTrue(VoiceAgentDockLayout.shouldIgnoreMouseEvents(
            at: CGPoint(x: panel.maxX - 1, y: panel.minY + 1),
            iconCenters: [], pageControlsRect: controls, expandedCardRect: nil))
    }

    func testPinnedAgentReturnsAfterHoveringAnotherAgent() {
        let pinned = UUID()
        let other = UUID()
        var state = VoiceAgentDockExpansionState()
        state.togglePin(pinned)
        XCTAssertEqual(state.visibleID, pinned)
        state.beginHover(other)
        XCTAssertEqual(state.visibleID, other)
        let generation = state.beginHoverExit()
        state.completeHoverExit(other, generation: generation)
        XCTAssertEqual(state.visibleID, pinned)
    }

    func testEnteringCardCancelsStaleAvatarHoverExit() {
        let agent = UUID()
        var state = VoiceAgentDockExpansionState()
        state.beginHover(agent)
        let staleExit = state.beginHoverExit()
        state.beginHover(agent)
        state.completeHoverExit(agent, generation: staleExit)
        XCTAssertEqual(state.visibleID, agent)
    }
}
