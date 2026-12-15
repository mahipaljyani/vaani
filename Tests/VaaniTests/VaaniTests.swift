import XCTest
@testable import Vaani

final class VaaniTests: XCTestCase {

    // MARK: My Words

    func testWordsAreTrimmedSplitAndDeduplicated() {
        XCTAssertEqual(Settings.words(from: "  Vaani \n\nKubernetes, New Delhi\nvaani\n"), ["Vaani", "Kubernetes", "New Delhi"])
        XCTAssertEqual(Settings.words(from: " \n , "), [])
    }

    func testWordsAreCapped() {
        XCTAssertEqual(Settings.words(from: (0..<150).map { "w\($0)" }.joined(separator: "\n")).count, 100)
        XCTAssertEqual(Settings.words(from: String(repeating: "x", count: 51) + "\nok"), ["ok"])
    }

    // MARK: Recent Dictations

    func testHistoryKeepsTheNewest25AndMovesRepeatsUp() {
        History.clear()
        defer { History.clear() }
        for i in 1...30 { History.add("item \(i)") }
        XCTAssertEqual(History.items.count, 25)
        XCTAssertEqual(History.items.first, "item 30")
        History.add("item 10")
        History.add("   ")
        XCTAssertEqual(History.items.first, "item 10")
        XCTAssertEqual(History.items.count, 25)
    }

    func testHistoryTitleIsOneShortLine() {
        XCTAssertEqual(History.title("one\ntwo"), "one two")
        XCTAssertLessThanOrEqual(History.title(String(repeating: "word ", count: 40)).count, 60)
    }

    // MARK: Log

    func testLogTrimKeepsTheLastLines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vaani-test-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try (1...1000).map { "line \($0)\n" }.joined().write(to: url, atomically: true, encoding: .utf8)
        Log.trim(url, keep: 200)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("line 801\n"))
        XCTAssertTrue(text.hasSuffix("line 1000\n"))
        Log.trim(url, keep: 200)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // MARK: The four-line transcript

    private static let speech = "So today I want to talk about the café on the corner, the one with the green door 🚪 and the "
        + "very small tables, because it's where this whole idea started. We were sitting there for hours, writing on "
        + "napkins, and somebody said that typing is the slowest part of thinking. I didn't believe it at first, but "
        + "then I tried speaking my notes for a week, and I never went back to the keyboard for anything longer than a line."

    @MainActor func testLinesNeverRewrapAsWordsArrive() throws {
        _ = TranscriptFitter.fit(committed: "reset", interim: "", settled: false)
        let words = Self.speech.split(separator: " ")
        var seen: [Int: String] = [:]
        var newest = 0
        for n in 1...words.count {
            let text = words.prefix(n).joined(separator: " ")
            let fit = try XCTUnwrap(TranscriptFitter.fit(committed: "", interim: text, settled: false))
            XCTAssertLessThanOrEqual(fit.rows.count, 4)
            let shown = fit.rows.map { String($0.text.characters) }
            XCTAssertTrue(text.hasSuffix(shown.joined().trimmingCharacters(in: .whitespaces)), "shows the end of the text")
            for (row, line) in zip(fit.rows, shown) {
                // A line may still grow while it's the last one; after that it has to stay as it is.
                if row.id < newest, let before = seen[row.id] {
                    XCTAssertEqual(line.trimmingCharacters(in: .whitespaces), before.trimmingCharacters(in: .whitespaces))
                }
                seen[row.id] = line
            }
            newest = fit.rows.last!.id
        }
        XCTAssertGreaterThan(newest, 4, "the sample has to be long enough to scroll")
    }

    @MainActor func testShorterRevisionStillFillsFourLinesAndNewDictationStartsOver() throws {
        _ = TranscriptFitter.fit(committed: "", interim: Self.speech, settled: false)
        let shorter = try XCTUnwrap(TranscriptFitter.fit(committed: "", interim: String(Self.speech.dropLast(60)), settled: false))
        XCTAssertEqual(shorter.rows.count, 4)
        XCTAssertTrue(shorter.clipped)
        let fresh = try XCTUnwrap(TranscriptFitter.fit(committed: "", interim: "Hello", settled: false))
        XCTAssertEqual(fresh.rows.map(\.id), [0])
        XCTAssertFalse(fresh.clipped)
    }
}
