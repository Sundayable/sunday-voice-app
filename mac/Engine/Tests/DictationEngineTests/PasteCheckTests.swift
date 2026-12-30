import AppKit
import XCTest
@testable import DictationEngine

/// Paste read-back: a transcript counts as pasted only if the field now contains it once more than
/// before; otherwise it stays on the clipboard.
final class PasteCheckTests: XCTestCase {
    func testLandedWhenTheTextAppearsOnceMore() {
        XCTAssertTrue(Paster.pasteLanded(before: "", after: "Send it to Lauren.", inserted: "Send it to Lauren."))
        XCTAssertTrue(Paster.pasteLanded(before: "Hi. ", after: "Hi. 내일 보내 주세요", inserted: " 내일 보내 주세요"))
        // The same sentence already in the document: needs one more occurrence.
        XCTAssertFalse(Paster.pasteLanded(before: "확인해줘", after: "확인해줘", inserted: "확인해줘"))
        XCTAssertTrue(Paster.pasteLanded(before: "확인해줘", after: "확인해줘 확인해줘", inserted: "확인해줘"))
    }

    func testFieldsThatReflowWhitespaceStillCount() {
        XCTAssertTrue(Paster.pasteLanded(before: "", after: "Line one\nline two", inserted: "Line one line two"))
        XCTAssertFalse(Paster.pasteLanded(before: "draft", after: "draft", inserted: "Line one line two"))
        XCTAssertTrue(Paster.pasteLanded(before: "x", after: "x", inserted: "   "), "nothing to check")
    }

    func testSmartPunctuationAndAutoCapitalizationStillCount() {
        // macOS Notes / Mail / TextEdit / Pages substitute smart quotes, dashes, ellipsis, and leading caps.
        XCTAssertTrue(Paster.pasteLanded(before: "", after: "Don’t wait…", inserted: "don't wait..."))
        XCTAssertTrue(Paster.pasteLanded(before: "Note: ", after: "Note: “Hello” — team", inserted: "\"Hello\" -- team"))
        XCTAssertTrue(Paster.pasteLanded(before: "", after: "확인해 주세요…", inserted: "확인해 주세요..."))
        // Still reports failure when the field did not actually gain the pasted text.
        XCTAssertFalse(Paster.pasteLanded(before: "Don’t wait…", after: "Don’t wait…", inserted: "don't wait..."))
        XCTAssertFalse(Paster.pasteLanded(before: "draft", after: "draft", inserted: "don't wait..."))
    }

    func testListsAndTablesAreNotTextFields() {
        for role in ["AXOutline", "AXTable", "AXList", "AXWindow"] { XCTAssertTrue(Paster.nonTextRoles.contains(role), role) }
        for role in ["AXTextArea", "AXTextField", "AXComboBox", "AXWebArea", "AXGroup"] { XCTAssertFalse(Paster.nonTextRoles.contains(role), role) }
    }

    /// macOS reports the window as focused when an app draws its own text view (GPU terminals, editors).
    @MainActor func testCustomDrawnTextViewIsReportedAsItsWindow() {
        final class Canvas: NSView { override var acceptsFirstResponder: Bool { true } }
        func focusedRole(_ view: NSView) -> String? {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            XCTAssertTrue(window.makeFirstResponder(view))
            return (window.accessibilityFocusedUIElement as? NSAccessibilityProtocol)?.accessibilityRole()?.rawValue
        }
        XCTAssertEqual(focusedRole(Canvas()), "AXWindow")
        XCTAssertEqual(focusedRole(NSTextView()), "AXTextArea")
    }

    func testWindowFocusIsRefusedOnlyWhenTheWindowExposesATextInput() {
        struct Node { let role: String?; var children: [Node]? = [] }
        func hides(_ root: Node, limit: Int = 400, expired: Bool = false) -> Bool {
            Paster.hidesTextInput(root: root, limit: limit, expired: { expired }, children: { $0.children }, role: { $0.role })
        }
        let titleBar = [Node(role: "AXButton"), Node(role: "AXButton"), Node(role: "AXButton")]
        // Custom-drawn terminal or editor: only window controls, or labels without any text input.
        XCTAssertTrue(hides(Node(role: "AXWindow", children: titleBar)))
        XCTAssertTrue(hides(Node(role: "AXWindow", children: titleBar + [Node(role: "AXGroup", children: [Node(role: "AXStaticText"), Node(role: nil)])])))
        // A chat or browser window with nothing focused still shows the held pill.
        for role in ["AXTextArea", "AXTextField", "AXComboBox", "AXWebArea"] {
            XCTAssertFalse(hides(Node(role: "AXWindow", children: titleBar + [Node(role: "AXSplitGroup", children: [Node(role: role)])])), role)
        }
        // Unknown stays refused: unreadable, too slow, or too large to finish.
        XCTAssertFalse(hides(Node(role: "AXWindow", children: nil)))
        XCTAssertFalse(hides(Node(role: "AXWindow", children: titleBar), expired: true))
        XCTAssertFalse(hides(Node(role: "AXWindow", children: titleBar), limit: 2))
    }

    func testDeliveryRecordRoundTrips() throws {
        let r = DeliveryRecord(id: "a", text: "안녕", mode: .english, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap",
                               at: Date(timeIntervalSince1970: 1_790_000_000), outcome: .failed, failureReason: "secure_field")
        XCTAssertEqual(try JSONDecoder().decode(DeliveryRecord.self, from: JSONEncoder().encode(r)), r)
        // Legacy records without `failureReason` decode cleanly with nil.
        let legacy = #"{"id":"b","text":"hi","mode":"bilingual","at":1790000000,"outcome":"failed"}"#
        let decoded = try JSONDecoder().decode(DeliveryRecord.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.id, "b")
        XCTAssertEqual(decoded.outcome, .failed)
        XCTAssertNil(decoded.failureReason)
    }
}
