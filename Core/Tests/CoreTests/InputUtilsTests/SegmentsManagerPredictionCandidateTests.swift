@testable import Core
import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary
import Testing

private func makeCandidate(text: String, reading: String) -> Candidate {
    Candidate(
        text: text,
        value: 0,
        composingCount: .inputCount(reading.count),
        lastMid: MIDData.一般.mid,
        data: [.init(word: text, ruby: reading.toKatakana(), cid: CIDData.一般名詞.cid, mid: MIDData.一般.mid, value: 0)]
    )
}

private func makePredictionSegmentsManager() -> SegmentsManager {
    SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
}

@Test func testMakePredictionCandidateDeletesTrailingASCIIUsedForMatching() async throws {
    let source = makeCandidate(text: "おはようございます", reading: "おはようございます")
    let candidate = SegmentsManager.makePredictionCandidate(
        currentTarget: "おはようございm",
        candidate: source
    )

    #expect(candidate?.displayText == "おはようございます")
    #expect(candidate?.appendText == "ます")
    #expect(candidate?.deleteCount == 1)
}

@Test func testMakePredictionCandidateKeepsDeleteCountZeroWithoutTrailingASCII() async throws {
    let candidate = SegmentsManager.makePredictionCandidate(
        currentTarget: "おはようござい",
        candidate: makeCandidate(text: "おはようございます", reading: "おはようございます")
    )

    #expect(candidate?.displayText == "おはようございます")
    #expect(candidate?.appendText == "ます")
    #expect(candidate?.deleteCount == 0)
}

@MainActor
@Test func testAcceptPredictionCandidateCompletesReadingAndContinuesRomanInput() throws {
    let manager = makePredictionSegmentsManager()
    manager.insertAtCursorPosition("hida", inputStyle: .roman2kana)
    manager.acceptPredictionCandidate(makeCandidate(text: "←", reading: "ひだり"))
    #expect(manager.convertTarget == "ひだり")
    #expect(manager.getCurrentMarkedText(inputState: .composing).map(\.content).joined() == "←")

    let committed = try #require(manager.commitBeforeContinuingInput(inputState: .composing, pieces: [.character("n")], inputStyle: .roman2kana, commit: { _ in #expect(manager.isEmpty) }))
    #expect(committed.text == "←")
    #expect(!committed.consumedInput)
    #expect(manager.isEmpty)
    manager.insertAtCursorPosition("nimagaru", inputStyle: .roman2kana)
    #expect(manager.convertTarget == "にまがる")
}

@MainActor
@Test func testAcceptPredictionCandidateReplacesPendingRomanSuffix() throws {
    let manager = makePredictionSegmentsManager()
    manager.insertAtCursorPosition("arigat", inputStyle: .roman2kana)
    manager.acceptPredictionCandidate(makeCandidate(text: "有難う", reading: "ありがとう"))

    #expect(manager.convertTarget == "ありがとう")
    #expect(manager.getCurrentMarkedText(inputState: .composing).map(\.content).joined() == "有難う")
    #expect(manager.commitMarkedText(inputState: .composing) == "有難う")
    #expect(manager.isEmpty)
}

@MainActor
@Test func testAcceptPredictionCandidateRejectsStaleCandidateWithoutEditingInput() throws {
    let manager = makePredictionSegmentsManager()
    manager.insertAtCursorPosition("こんにちは", inputStyle: .direct)
    manager.acceptPredictionCandidate(makeCandidate(text: "今晩は", reading: "こんばんは"))

    #expect(manager.convertTarget == "こんにちは")
}

@MainActor
@Test func testAcceptTypoCorrectionPredictionCandidateReplacesReading() throws {
    let manager = makePredictionSegmentsManager()
    manager.insertAtCursorPosition("こんびんは", inputStyle: .direct)
    let prediction = try #require(SegmentsManager.makeBackspaceTypoCorrectionPredictionCandidate(
        currentConvertTarget: manager.convertTarget,
        targetReading: "こんばんは",
        displayText: "今晩は"
    ))

    manager.acceptTypoCorrectionPredictionCandidate(prediction)

    #expect(manager.convertTarget == "こんばんは")
    #expect(manager.getCurrentMarkedText(inputState: .composing).map(\.content).joined() == "今晩は")
    #expect(manager.commitMarkedText(inputState: .composing) == "今晩は")
    #expect(manager.isEmpty)
}

@MainActor
@Test func testAcceptedPredictionDoesNotSurviveBackspaceOrExplicitConversion() throws {
    let manager = makePredictionSegmentsManager()
    manager.insertAtCursorPosition("arigat", inputStyle: .roman2kana)
    manager.acceptPredictionCandidate(makeCandidate(text: "有難う", reading: "ありがとう"))
    manager.deleteBackwardFromCursorPosition(skipUpdate: true)
    #expect(manager.convertTarget == "ありがと")
    #expect(manager.getCurrentMarkedText(inputState: .composing).map(\.content).joined() == "ありがと")
    manager.stopComposition()
    manager.insertAtCursorPosition("arigat", inputStyle: .roman2kana)
    manager.acceptPredictionCandidate(makeCandidate(text: "有難う", reading: "ありがとう"))
    manager.beginCandidateSelection(inputStyle: .roman2kana)
    guard case .selecting(let candidates, let selectionIndex) = manager.getCurrentCandidateWindow(inputState: .selecting), candidates.count >= 2 else {
        Issue.record("First Space must expose at least two ordinary conversion candidates")
        return
    }
    #expect(selectionIndex == 0)
    #expect(manager.selectedCandidate == candidates[0])
    manager.requestSelectingNextCandidate()
    #expect(manager.selectedCandidate == candidates[1])
    #expect(manager.getCurrentMarkedText(inputState: .selecting).first(where: { $0.focus == .focused })?.content == candidates[1].text)
    manager.stopComposition()
    #expect(manager.getCurrentMarkedText(inputState: .composing).map(\.content).joined().isEmpty)
}
