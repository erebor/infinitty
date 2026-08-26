import XCTest

@testable import InfinittyKit

final class ComposerCompletionTests: XCTestCase {

    // MARK: Trigger detection

    func testAtFiresAtStartAndAfterWhitespace() {
        XCTAssertEqual(ComposerCompletion.trigger(in: "@Sour")?.query, "Sour")
        XCTAssertEqual(
            ComposerCompletion.trigger(in: "look at @Sour")?.query, "Sour")
        XCTAssertEqual(ComposerCompletion.trigger(in: "@")?.query, "")
    }

    func testAtDoesNotFireMidWord() {
        // An email address must not open a file menu.
        XCTAssertNil(ComposerCompletion.trigger(in: "jason@bouncingfish.com"))
        XCTAssertNil(ComposerCompletion.trigger(in: "foo@bar"))
    }

    func testSlashOnlyFiresAtTheStartOfTheMessage() {
        XCTAssertEqual(ComposerCompletion.trigger(in: "/rel")?.query, "rel")
        XCTAssertEqual(ComposerCompletion.trigger(in: "/")?.query, "")
        // Paths are full of slashes; a menu mid-path would be unusable.
        XCTAssertNil(ComposerCompletion.trigger(in: "open Sources/App"))
        XCTAssertNil(ComposerCompletion.trigger(in: "run the /thing please"))
    }

    func testWhitespaceEndsTheToken() {
        XCTAssertNil(ComposerCompletion.trigger(in: "@Sources/App.swift "))
        XCTAssertNil(ComposerCompletion.trigger(in: "plain text"))
        XCTAssertNil(ComposerCompletion.trigger(in: ""))
    }

    func testCaretPositionIsRespected() {
        // Caret sits right after "@So", before " and more".
        let text = "@So and more"
        let trigger = ComposerCompletion.trigger(in: text, caret: 3)
        XCTAssertEqual(trigger?.query, "So")
        XCTAssertEqual(trigger?.start, 0)
        XCTAssertEqual(trigger?.end, 3)
    }

    func testPathCharactersStayInsideTheToken() {
        XCTAssertEqual(
            ComposerCompletion.trigger(in: "@Sources/InfinittyKit/App.sw")?.query,
            "Sources/InfinittyKit/App.sw")
    }

    // MARK: Insertion

    func testApplyReplacesTokenAndPlacesCaret() {
        let text = "look at @App"
        let trigger = ComposerCompletion.trigger(in: text)!
        let suggestion = ComposerCompletion.Suggestion(
            kind: .file, label: "Sources/App.swift")
        let result = ComposerCompletion.apply(
            suggestion, to: text, trigger: trigger)
        XCTAssertEqual(result.text, "look at @Sources/App.swift ")
        XCTAssertEqual(result.caret, result.text.count)
    }

    func testApplyKeepsTrailingTextAndDoesNotDoubleSpace() {
        let text = "@App and then"
        let trigger = ComposerCompletion.trigger(in: text, caret: 4)!
        let suggestion = ComposerCompletion.Suggestion(
            kind: .file, label: "Sources/App.swift")
        let result = ComposerCompletion.apply(
            suggestion, to: text, trigger: trigger)
        XCTAssertEqual(result.text, "@Sources/App.swift and then")
    }

    func testCommandInsertionUsesSlash() {
        let text = "/rel"
        let trigger = ComposerCompletion.trigger(in: text)!
        let suggestion = ComposerCompletion.Suggestion(
            kind: .skill, label: "releasing-infinitty")
        let result = ComposerCompletion.apply(
            suggestion, to: text, trigger: trigger)
        XCTAssertEqual(result.text, "/releasing-infinitty ")
    }

    // MARK: Ranking

    private func skills(_ names: [String]) -> [ComposerCompletion.Suggestion] {
        names.map { .init(kind: .skill, label: $0) }
    }

    func testExactAndPrefixMatchesOutrankLooseOnes() {
        let ranked = ComposerCompletion.rank(
            skills(["releasing-infinitty", "release-notes", "rel"]),
            query: "rel")
        XCTAssertEqual(ranked.first?.label, "rel")
    }

    func testSubsequenceMatchingFindsHyphenatedSkills() {
        let ranked = ComposerCompletion.rank(
            skills(["releasing-infinitty", "infinitty-control", "brainstorming"]),
            query: "relinf")
        XCTAssertEqual(ranked.first?.label, "releasing-infinitty")
    }

    func testNonMatchesAreExcluded() {
        let ranked = ComposerCompletion.rank(
            skills(["brainstorming", "debug"]), query: "zzz")
        XCTAssertTrue(ranked.isEmpty)
    }

    func testEmptyQueryReturnsTheHeadOfTheList() {
        let ranked = ComposerCompletion.rank(
            skills(["a", "b", "c"]), query: "", limit: 2)
        XCTAssertEqual(ranked.map(\.label), ["a", "b"])
    }

    func testRankingIsCappedForLargeCatalogues() {
        // This machine has 343 skills installed; the menu must stay short.
        let many = skills((0..<400).map { "skill-\($0)" })
        XCTAssertEqual(ComposerCompletion.rank(many, query: "skill").count, 12)
    }
}

final class ComposerHistoryTests: XCTestCase {

    func testUpWalksBackwardsAndStopsAtTheOldest() {
        var history = ComposerHistory()
        history.record("first")
        history.record("second")

        XCTAssertEqual(history.previous(current: ""), "second")
        XCTAssertEqual(history.previous(current: ""), "first")
        XCTAssertNil(history.previous(current: ""), "must not wrap around")
    }

    func testDownRestoresTheStashedDraft() {
        var history = ComposerHistory()
        history.record("sent")

        XCTAssertEqual(history.previous(current: "half typed"), "sent")
        XCTAssertEqual(history.next(), "half typed")
        XCTAssertFalse(history.isBrowsing)
    }

    func testDownDoesNothingWhenNotBrowsing() {
        var history = ComposerHistory()
        history.record("sent")
        XCTAssertNil(history.next())
    }

    func testRecordingEndsTheWalk() {
        var history = ComposerHistory()
        history.record("one")
        _ = history.previous(current: "draft")
        XCTAssertTrue(history.isBrowsing)

        history.record("two")
        XCTAssertFalse(history.isBrowsing)
        XCTAssertNil(history.draft)
    }

    func testConsecutiveDuplicatesAreNotStored() {
        var history = ComposerHistory()
        history.record("same")
        history.record("same")
        XCTAssertEqual(history.entries, ["same"])
    }

    func testBlankPromptsAreIgnored() {
        var history = ComposerHistory()
        history.record("   \n ")
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testHistoryIsTrimmedToTheLimit() {
        var history = ComposerHistory()
        for index in 0...(ComposerHistory.limit + 10) {
            history.record("prompt \(index)")
        }
        XCTAssertEqual(history.entries.count, ComposerHistory.limit)
        XCTAssertEqual(
            history.entries.last, "prompt \(ComposerHistory.limit + 10)")
    }

    func testEmptyHistoryIgnoresUp() {
        var history = ComposerHistory()
        XCTAssertNil(history.previous(current: "typing"))
    }
}
