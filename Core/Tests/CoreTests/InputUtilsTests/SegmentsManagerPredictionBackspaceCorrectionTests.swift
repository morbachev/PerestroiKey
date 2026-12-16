@testable import Core
import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary
import Testing

@Test func testMakeBackspaceTypoCorrectionPredictionCandidateRecalculatesEditOperationForCurrentInput() async throws {
    let candidate = SegmentsManager.makeBackspaceTypoCorrectionPredictionCandidate(
        currentConvertTarget: "くだし",
        targetReading: "ください",
        displayText: "下さい"
    )

    #expect(candidate?.displayText == "下さい")
    #expect(candidate?.appendText == "さい")
    #expect(candidate?.deleteCount == 1)
}

@Test func testMakeBackspaceTypoCorrectionPredictionCandidateKeepsDisplayTextAndUpdatesAppendTextOnFurtherDelete() async throws {
    let candidate = SegmentsManager.makeBackspaceTypoCorrectionPredictionCandidate(
        currentConvertTarget: "くだ",
        targetReading: "ください",
        displayText: "下さい"
    )

    #expect(candidate?.displayText == "下さい")
    #expect(candidate?.appendText == "さい")
    #expect(candidate?.deleteCount == 0)
}

@Test func testPreferredPredictionCandidatesPreferTypoCorrectionCandidates() async throws {
    let typoCorrection = SegmentsManager.PredictionCandidate(
        displayText: "下さい",
        appendText: "さい",
        deleteCount: 1
    )
    let prediction = SegmentsManager.PredictionCandidate(
        displayText: "くださいました",
        appendText: "ました"
    )

    let candidates = SegmentsManager.preferredPredictionCandidates(
        typoCorrectionCandidates: [typoCorrection],
        predictionCandidates: [prediction]
    )

    #expect(candidates == [typoCorrection])
}

@Test func testPreferredPredictionCandidatesFallbackToPredictionCandidates() async throws {
    let prediction = SegmentsManager.PredictionCandidate(
        displayText: "くださいました",
        appendText: "ました"
    )

    let candidates = SegmentsManager.preferredPredictionCandidates(
        typoCorrectionCandidates: [],
        predictionCandidates: [prediction]
    )

    #expect(candidates == [prediction])
}

@Test func testShouldPresentTypoCorrectionPredictionCandidateReturnsFalseForMatchingPreviousComposingDisplay() async throws {
    // 削除前の previousComposingText と同じ表示候補は、訂正候補として出さない。
    let shouldPresent = SegmentsManager.shouldPresentTypoCorrectionPredictionCandidate(
        candidateDisplayText: "下さい",
        previousComposingDisplayText: "下さい"
    )

    #expect(shouldPresent == false)
}

@Test func testShouldPresentTypoCorrectionPredictionCandidateReturnsTrueForDifferentPreviousComposingDisplay() async throws {
    // 削除前の previousComposingText と異なる表示候補だけを、訂正候補として出す。
    let shouldPresent = SegmentsManager.shouldPresentTypoCorrectionPredictionCandidate(
        candidateDisplayText: "下さい",
        previousComposingDisplayText: "ください"
    )

    #expect(shouldPresent == true)
}

@Test func typingCorrectionGeneratesGenericEdits() {
    let keys = TypingTypoEdits.rawVariants("abc")
    #expect(keys.contains("ac"))
    #expect(keys.contains("bac"))
    #expect(keys.contains("abbc"))
    #expect(!keys.contains("abc"))
    #expect(TypingTypoEdits.rawVariants("ABC").isEmpty)
    let readings = TypingTypoEdits.variants(of: "あいう") { _ in ["え"] }
    #expect(readings["あう"] != nil)
    #expect(readings["あうい"] != nil)
    #expect(readings["あえいう"] != nil)
    #expect(readings["あえう"] != nil)
    #expect(readings["あいう"] == nil)
}

@Test func typingCorrectionMergesWithoutReplacingOrdinaryCandidates() {
    func candidate(_ text: String) -> Candidate {
        Candidate(text: text, value: 0, composingCount: .inputCount(3), lastMid: 0, data: [])
    }
    let ordinary = [candidate("甲"), candidate("乙"), candidate("丙")]
    let corrected = [candidate("乙"), candidate("訂正"), candidate("別の訂正"), candidate("訂正")]
    #expect(SegmentsManager.mergeTypingCorrectionCandidates(ordinary: ordinary, corrected: corrected, insertionIndex: 1).map(\.text) == ["甲", "訂正", "乙", "丙"])
    // 訂正が遅れて到着しても、既に選んだ2番目の候補は移動しない。
    #expect(SegmentsManager.mergeTypingCorrectionCandidates(ordinary: ordinary, corrected: corrected, insertionIndex: 2).map(\.text) == ["甲", "乙", "訂正", "丙"])
}

@Test func typingCorrectionRejectsUnnecessaryEdits() {
    #expect(TypingTypoEdits.editDistance("アイウ", "アウイ") == 1)
    #expect(TypingTypoEdits.editDistance("", "ア") == 1)
    #expect(!TypingTypoEdits.isPlausibleReading(original: "セイドハ", proposed: "ノセイドハ", rawEvidence: true))
    #expect(!TypingTypoEdits.isPlausibleReading(original: "セイドハ", proposed: "セイドハネ", rawEvidence: false))
    #expect(!TypingTypoEdits.acceptsReading(original: "セイドハ", proposed: "ガイドハ", improvement: 4, originalMean: -4, rawEvidence: false))
    #expect(!TypingTypoEdits.acceptsReading(original: "セイドハ", proposed: "セイロハ", improvement: 3, originalMean: -2, rawEvidence: true))
    #expect(TypingTypoEdits.acceptsReading(original: "アリアトウ", proposed: "アリガトウ", improvement: 5, originalMean: -4, rawEvidence: false))
    #expect(!TypingTypoEdits.dictionarySupportsCorrection(originalValue: -12, originalLength: 4, correctedValue: -13, correctedLength: 4))
    #expect(TypingTypoEdits.dictionarySupportsCorrection(originalValue: -24, originalLength: 5, correctedValue: -12, correctedLength: 5))
}

// モデルはリポジトリに含めない。配布ZIPの検証工程で必ず正規モデルを指定する。
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["PK_CORRECTION_MODEL"] != nil, "Requires the separately downloaded upstream input model"))
func typingCorrectionModelAcceptance() async throws {
    let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PK_CORRECTION_MODEL"]), isDirectory: true)
    try #require(try DebugTypoCorrectionWeights.validateWeights(modelDirectoryURL: directory))
    let style: InputStyle = .mapped(id: .defaultRomanToKana)
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let converter = KanaKanjiConverter.withDefaultDictionary()
    let options = ConvertRequestOptions(
        requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled,
        keyboardLanguage: .ja_JP, learningType: .nothing,
        memoryDirectoryURL: scratch, sharedContainerURL: scratch,
        textReplacer: .withDefaultEmojiDictionary(), specialCandidateProviders: nil,
        zenzaiMode: .off, typoCorrectionMode: .disabled, metadata: nil
    )
    let errors: [(String, String)] = [
        ("ariatou", "ありがとう"),
        ("onegashimasu", "おねがいします"),
        ("onegashiimasu", "おねがいします"),
        ("konichiwa", "こんにちは"),
        ("konnichiwa", "こんにちは"),
        ("kaishuou", "かいしょう"),
        ("ohayougozainasu", "おはようございます"),
        ("konnichiha", "こんにちは")
    ]
    let controls: [(String, String)] = [
        ("arigatou", "ありがとう"),
        ("onegaishimasu", "おねがいします"),
        ("shisutemukaihatsu", "しすてむかいはつ"),
        ("sakuramochi", "さくらもち"),
        ("seidoha", "せいどは"),
        ("kaishou", "かいしょう"),
        ("gakusei", "がくせい"),
        ("getsuyoubi", "げつようび"),
        ("kyouha", "きょうは"),
        ("nyuuryoku", "にゅうりょく"),
        ("kakuninshita", "かくにんした"),
        ("henshuu", "へんしゅう")
    ]
    var hits = 0
    var falsePositives = 0
    for (keys, expected) in errors + controls {
        var input = ComposingText()
        input.insertAtCursorPosition(keys, inputStyle: style)
        let isError = errors.contains { $0.0 == keys }
        if !isError {
            #expect(input.convertTarget == expected)
        }
        let alternatives = TypingTypoEdits.rawReadings(keys, inputStyle: style)
        let started = Date()
        let readings = await TypingTypoRanker.shared.rank(target: input.convertTarget, leftContext: "", rawAlternatives: alternatives, modelDirectory: directory)
        let selected = SegmentsManager.selectTypingCorrectionCandidate(converter: converter, original: input, options: options, readings: readings)
        let acceptedReading = selected?.data.map(\.ruby).joined().toHiragana()
        if isError, acceptedReading == expected {
            hits += 1
        }
        if !isError, selected != nil {
            falsePositives += 1
        }
        if keys == "seidoha" {
            #expect(selected == nil)
        }
        print("PK-ACCEPT keys=\(keys) expected=\(expected) ms=\(Int(Date().timeIntervalSince(started) * 1000)) candidates=\(readings) accepted=\(acceptedReading ?? "none")")
    }
    print("PK-ACCEPT summary hits=\(hits)/\(errors.count) falsePositives=\(falsePositives)/\(controls.count)")
    // 表示される1件で従来の最低訂正数を維持し、正常入力12例で過剰訂正を1例以下に抑える。
    #expect(hits >= 4)
    #expect(falsePositives <= 1)
}
