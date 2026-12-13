import XCTest
import PitchLaneCore

final class SungNoteFilterTests: XCTestCase {
    typealias Word = LyricListenMatcher.HeardWord

    private func notes(_ starts: [Double]) -> [SongNote] {
        starts.map { SongNote(start: $0, duration: 0.4, pitch: 60) }
    }

    func testPhrasesWithoutWordsAreLeftOut() {
        let sung = notes([1, 1.5, 2])
        let solo = notes([5, 5.5, 6, 6.5])
        let hummedIntoSung = notes(stride(from: 9.0, through: 13.0, by: 0.5).map { $0 })
        let words = [
            Word(text: "hello", time: 1.2), Word(text: "there", time: 1.8),
            Word(text: "sing", time: 11.5), Word(text: "along", time: 12), Word(text: "now", time: 12.5),
        ]
        let result = SungNoteFilter.keepSung((hummedIntoSung + solo + sung).reversed(), words: words)
        XCTAssertEqual(result.keptPhrases, 2)
        XCTAssertEqual(result.removedPhrases, 1)
        XCTAssertEqual(result.removedNotes, 4 + 3)
        XCTAssertEqual(result.notes.map(\.start), [1, 1.5, 2] + stride(from: 10.5, through: 13.0, by: 0.5).map { $0 })
    }

    func testWithoutWordsNothingIsLeftOut() {
        let input = notes([1, 1.5, 5, 5.5])
        XCTAssertEqual(SungNoteFilter.keepSung(input, words: []).notes, input)
        XCTAssertEqual(SungNoteFilter.keepSung(input, words: [Word(text: "!!", time: 1)]).removedNotes, 0)
        XCTAssertEqual(SungNoteFilter.keepSung(input, words: [Word(text: "hi", time: .nan)]).removedNotes, 0)
        XCTAssertEqual(SungNoteFilter.keepSung([], words: [Word(text: "hi", time: 1)]).notes, [])
    }

    func testPhrases() {
        XCTAssertEqual(SungNoteFilter.phrases([]), [])
        XCTAssertEqual(SungNoteFilter.phrases(notes([1])), [0..<1])
        XCTAssertEqual(SungNoteFilter.phrases(notes([1, 1.5, 3, 3.4])), [0..<2, 2..<4])
    }

    func testTheSettingIsOnByDefault() throws {
        XCTAssertTrue(AppSettings().onlySungNotes)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).onlySungNotes)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: Data(#"{"onlySungNotes":false}"#.utf8)).onlySungNotes)
    }
}
