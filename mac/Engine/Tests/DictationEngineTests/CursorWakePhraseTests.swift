import XCTest
@testable import DictationEngine

final class CursorWakePhraseTests: XCTestCase {
    func testStripsOnlyLeadingWakePhraseAndPreservesDictatedWords() {
        let wake = CursorWakePhrase()
        for prefix in ["Hey Sunday ", "hey sunday, ", "“HEY SUNDAY!” ", "Hey, Sundae — ",
                       "헤이 선데이 ", "헤이 썬데이. ", "헤이선데이, ", "해이 선대이: ", "Hey 선데이 "] {
            XCTAssertEqual(wake.strip(from: prefix + "다 들렸는지 확인해 줘 입력완료"), "다 들렸는지 확인해 줘 입력완료")
        }
        for unchanged in ["Hey Sundayish", "Hey Sunday's schedule", "Hey Sundayable",
                          "오늘 Hey Sunday 테스트했어", "헤이 썬데이네요", "다 틀렸는지 확인해 줘"] {
            XCTAssertEqual(wake.strip(from: unchanged), unchanged)
        }
        XCTAssertEqual(wake.strip(from: "Hey Sunday. "), "")
        XCTAssertEqual(wake.strip(from: "Hey Sunday. “원문”"), "“원문”")
    }

    func testCustomPhraseIsLiteralAndDefaultPhrasesStillWork() {
        let wake = CursorWakePhrase(custom: "  Hello + Mac  ")
        XCTAssertEqual(wake.strip(from: "HELLO  + MAC, first words"), "first words")
        XCTAssertEqual(wake.strip(from: "Hello x Mac, first words"), "Hello x Mac, first words")
        XCTAssertEqual(wake.strip(from: "HEY SUNDAY, first words"), "first words")
        XCTAssertEqual(CursorWakePhrase(custom: "Hey").strip(from: "HEY SUNDAY, first words"), "first words")
        XCTAssertEqual(CursorWakePhrase(custom: "Hey Sunday Voice").strip(from: "Hey Sunday Voice, first words"), "first words")
    }
}
