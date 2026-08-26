import XCTest
@testable import InfinittyKit

final class AssistantAttachmentTextTests: XCTestCase {

    private func spooled(_ name: String) -> String {
        AssistantAttachmentText.directory.appendingPathComponent(name).path
    }

    func testPlainTextIsReturnedUntouched() {
        let (visible, attachments) = AssistantAttachmentText.split("fuck is going on?")

        XCTAssertEqual(visible, "fuck is going on?")
        XCTAssertTrue(attachments.isEmpty)
    }

    func testTypedTextKeepsPromptAndLiftsTrailingAttachment() {
        let path = spooled("A.png")
        let (visible, attachments) = AssistantAttachmentText.split("look at this\n\(path)")

        XCTAssertEqual(visible, "look at this")
        XCTAssertEqual(attachments.map(\.lastPathComponent), ["A.png"])
    }

    /// Attaching without typing sends paths alone. The bubble must end up with
    /// no text part at all rather than an empty one above the thumbnail.
    func testAttachmentOnlyMessageLeavesNoVisibleText() {
        let (visible, attachments) = AssistantAttachmentText.split(spooled("B.png"))

        XCTAssertEqual(visible, "")
        XCTAssertEqual(attachments.map(\.lastPathComponent), ["B.png"])
    }

    func testMultipleAttachmentsAreLiftedInOrder() {
        let text = "two\n\(spooled("A.png"))\n\(spooled("B.png"))"
        let (visible, attachments) = AssistantAttachmentText.split(text)

        XCTAssertEqual(visible, "two")
        XCTAssertEqual(attachments.map(\.lastPathComponent), ["A.png", "B.png"])
    }

    /// The whole safety argument rests on matching the spool directory. A path
    /// the user typed themselves must survive as literal text.
    func testUserTypedPathElsewhereIsNotSwallowed() {
        let text = "open /Users/me/Pictures/shot.png please"
        let (visible, attachments) = AssistantAttachmentText.split(text)

        XCTAssertEqual(visible, text)
        XCTAssertTrue(attachments.isEmpty)
    }

    func testUserTypedPathOnItsOwnLineOutsideSpoolDirSurvives() {
        let text = "/Users/me/Pictures/infinitty-attachments-notes.png"
        let (visible, attachments) = AssistantAttachmentText.split(text)

        XCTAssertEqual(visible, text)
        XCTAssertTrue(attachments.isEmpty)
    }

    func testInteriorBlankLinesInUserProseArePreserved() {
        let text = "first\n\nsecond\n\(spooled("A.png"))"
        let (visible, attachments) = AssistantAttachmentText.split(text)

        XCTAssertEqual(visible, "first\n\nsecond")
        XCTAssertEqual(attachments.count, 1)
    }

    func testMediaTypeDerivesFromExtension() {
        func media(_ name: String) -> String {
            AssistantAttachmentText.mediaType(for: URL(fileURLWithPath: "/tmp/\(name)"))
        }

        XCTAssertEqual(media("a.png"), "image/png")
        XCTAssertEqual(media("a.JPG"), "image/jpeg")
        XCTAssertEqual(media("a.jpeg"), "image/jpeg")
        XCTAssertEqual(media("a.tiff"), "image/tiff")
    }
}
