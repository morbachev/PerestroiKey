@testable import Core
import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary
import Testing

@MainActor
@Test func sharedConverterKeepsCompositionsIndependentAcrossDeactivation() {
    let converter = KanaKanjiConverter.withDefaultDictionary()
    func makeManager() -> SegmentsManager {
        SegmentsManager(
            kanaKanjiConverter: converter,
            applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
            containerURL: nil,
            context: .init(useZenzai: false)
        )
    }
    let first = makeManager()
    var second: SegmentsManager? = makeManager()

    first.insertAtCursorPosition("ohayou", inputStyle: .roman2kana)
    second?.insertAtCursorPosition("arigat", inputStyle: .roman2kana)
    #expect(first.convertTarget == "おはよう")
    #expect(second?.convertTarget == "ありがt")

    first.deactivate(flushLearningData: false)
    second?.insertAtCursorPosition("ou", inputStyle: .roman2kana)
    #expect(second?.convertTarget == "ありがとう")

    second = nil
    first.activate()
    #expect(first.convertTarget == "おはよう")
    first.insertAtCursorPosition("nihongo", inputStyle: .roman2kana)
    first.deleteBackwardFromCursorPosition()
    first.insertAtCursorPosition("go", inputStyle: .roman2kana)
    #expect(first.convertTarget == "おはようにほんご")
    first.update(requestRichCandidates: false)
    if case .selecting(let candidates, _) = first.getCurrentCandidateWindow(inputState: .selecting) {
        #expect(!candidates.isEmpty)
    } else {
        Issue.record("Expected conversion candidates after reactivation")
    }
}

@MainActor
@Test func reactivationKeepsPendingRomanInput() {
    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    manager.insertAtCursorPosition("arigat", inputStyle: .roman2kana)
    let pendingText = manager.getCurrentMarkedText(inputState: .composing)
    manager.deactivate(flushLearningData: false)
    manager.activate()
    #expect(manager.getCurrentMarkedText(inputState: .composing) == pendingText)
    manager.insertAtCursorPosition("ou", inputStyle: .roman2kana)
    #expect(manager.convertTarget == "ありがとう")
}

@MainActor
@Test func reactivationKeepsSelectedCandidateAndCommitEndsComposition() throws {
    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    manager.insertAtCursorPosition("nihongo", inputStyle: .roman2kana)
    manager.beginCandidateSelection(inputStyle: .roman2kana)
    manager.requestSelectingRow(1)
    let selected = try #require(manager.selectedCandidate)
    let markedText = manager.getCurrentMarkedText(inputState: .selecting)
    manager.deactivate(flushLearningData: false)
    manager.activate()
    #expect(manager.selectedCandidate == selected)
    #expect(manager.getCurrentMarkedText(inputState: .selecting) == markedText)
    guard case .selecting = manager.getCurrentCandidateWindow(inputState: .selecting) else {
        Issue.record("Expected conversion candidates after reactivation")
        return
    }
    #expect(manager.commitMarkedText(inputState: .selecting) == markedText.map(\.content).joined())
    manager.deactivate(flushLearningData: false)
    manager.activate()
    #expect(manager.isEmpty)
}

@MainActor
@Test func temporaryEnglishCompositionKeepsRawTextWithoutConversion() {
    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    manager.stopJapaneseInput()
    manager.insertAtCursorPosition(pieces: [.character("A")], inputStyle: .direct, skipUpdate: true)
    manager.insertAtCursorPosition("pple Love", inputStyle: .direct, skipUpdate: true)
    manager.deleteBackwardFromCursorPosition(skipUpdate: true)
    manager.insertAtCursorPosition("e", inputStyle: .direct, skipUpdate: true)
    #expect(manager.getCurrentMarkedText(inputState: .composing).map(\.content).joined() == "Apple Love")
    #expect(manager.requestTypoCorrectionPredictionCandidates().isEmpty)
    #expect(manager.requestPredictionCandidates().isEmpty)
    #expect(manager.commitMarkedText(inputState: .composing) == "Apple Love")
    #expect(manager.isEmpty)
}

@MainActor
@Test func sentenceConversionKeepsEveryClauseConvertedUntilEnter() throws {
    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    let reading = "きょうはがっこうにいきます"
    manager.insertAtCursorPosition(reading, inputStyle: .direct)
    manager.beginCandidateSelection(inputStyle: .direct)
    let first = manager.getCurrentMarkedText(inputState: .selecting)
    let parts = Array(first)
    let full = manager.getCurrentMarkedText(inputState: .previewing).map(\.content).joined()
    try #require(parts.count > 1, "Expected multiple clauses for the fixed test sentence; marked text: \(parts.map(\.content)); selected data: \(manager.selectedCandidate?.data ?? [])")
    #expect(parts.map(\.content).joined() == full)
    #expect(full != reading)
    #expect(parts[0].focus == .focused)
    #expect(parts.dropFirst().allSatisfy { $0.focus == .unfocused })
    let firstRubyCount = try #require(manager.selectedCandidate?.rubyCount)
    #expect(parts.dropFirst().map(\.content).joined() != String(reading.dropFirst(firstRubyCount)))

    manager.moveSentenceFocus(by: 1)
    let second = Array(manager.getCurrentMarkedText(inputState: .selecting))
    #expect(second.map(\.content) == parts.map(\.content))
    #expect(second[1].focus == .focused)
    #expect(manager.convertTarget == reading)
    // 2番目の文節の別候補を選んでも、前後の文節はそのまま。
    guard case .selecting(let choices, _) = manager.getCurrentCandidateWindow(inputState: .selecting) else {
        Issue.record("Expected candidates for the second clause")
        return
    }
    try #require(choices.count > 1)
    manager.requestSelectingNextCandidate()
    let changed = Array(manager.getCurrentMarkedText(inputState: .selecting))
    #expect(changed[1].content == choices[1].text)
    #expect(changed[0].content == parts[0].content)
    #expect(changed.dropFirst(2).map(\.content) == parts.dropFirst(2).map(\.content))
    manager.moveSentenceFocus(by: -1)
    let back = Array(manager.getCurrentMarkedText(inputState: .selecting))
    #expect(back.map(\.content) == changed.map(\.content))
    #expect(back[0].focus == .focused)
    #expect(!manager.isEmpty)
    #expect(manager.commitMarkedText(inputState: .selecting) == changed.map(\.content).joined())
    #expect(manager.isEmpty)

    manager.insertAtCursorPosition(reading, inputStyle: .direct)
    manager.beginCandidateSelection(inputStyle: .direct)
    let converted = manager.getCurrentMarkedText(inputState: .selecting).map(\.content).joined()
    let continued = try #require(manager.commitBeforeContinuingInput(inputState: .selecting, pieces: [.character("、")], inputStyle: .direct, commit: { _ in #expect(manager.isEmpty) }))
    #expect(continued.text == converted)
    #expect(continued.consumedInput)
    #expect(manager.convertTarget == "、")
    #expect(manager.getCurrentMarkedText(inputState: .composing).map(\.content).joined() == "、")
    let next = try #require(manager.commitBeforeContinuingInput(inputState: .composing, pieces: [.character("つ")], inputStyle: .direct, commit: { _ in #expect(manager.isEmpty) }))
    #expect(next.text == "、")
    #expect(!next.consumedInput)
    #expect(manager.isEmpty)
    manager.insertAtCursorPosition("つぎ", inputStyle: .direct)
    #expect(manager.convertTarget == "つぎ")
}

@MainActor
@Test(arguments: [true, false]) func sentencePunctuationHoldsMarkUntilEnterOrNextInput(liveConversion: Bool) throws {
    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    let reading = "きょうはがっこうにいきます"
    let style: InputStyle = .mapped(id: .defaultRomanToKana)
    let enter = KeyEventCore(modifierFlags: [], characters: "\r", charactersIgnoringModifiers: "\r", keyCode: 36)
    let space = KeyEventCore(modifierFlags: [], characters: " ", charactersIgnoringModifiers: " ", keyCode: 49)
    for key in [",", "."] {
        let event = KeyEventCore(modifierFlags: [], characters: key, charactersIgnoringModifiers: key, keyCode: key == "," ? 43 : 47)
        let action = UserAction.getUserAction(eventCore: event, inputLanguage: .japanese)
        guard case .input(let pieces) = action else {
            Issue.record("Expected physical punctuation input")
            continue
        }
        let punctuation = pieces.inputString(preferIntention: true)
        #expect(["、", "。", "，", "．"].contains(punctuation))
        for initialState in [InputState.composing, .selecting] {
            manager.insertAtCursorPosition("kyouhagakkouniikimasu", inputStyle: style)
            #expect(manager.commitBeforeContinuingInput(inputState: .composing, pieces: [.character("あ")], inputStyle: .direct, commit: { _ in Issue.record("Unexpected commit") }) == nil)
            #expect(manager.convertTarget == reading)
            if initialState == .selecting {
                let (spaceAction, spaceCallback) = InputState.composing.event(eventCore: space, userAction: .space(prefersFullWidthWhenInput: true), inputLanguage: .japanese, liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false)
                guard case .enterCandidateSelectionMode = spaceAction, case .transition(.selecting) = spaceCallback else {
                    Issue.record("Space must start conversion")
                    return
                }
                manager.beginCandidateSelection(inputStyle: style)
            }
            let (route, _) = initialState.event(eventCore: event, userAction: action, inputLanguage: .japanese, liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false)
            switch route {
            case .appendPieceToMarkedText, .commitMarkedTextAndAppendPieceToMarkedText:
                break
            default:
                Issue.record("Punctuation must use continuation route")
            }
            var hostText = ""
            let committed = try #require(manager.commitBeforeContinuingInput(inputState: initialState, pieces: pieces, inputStyle: style, commit: { text in
                hostText += text
                // IMK commitComposition の再入条件: ここに新しい marked text があってはいけない。
                #expect(manager.isEmpty)
                if !manager.isEmpty {
                    hostText += manager.commitMarkedText(inputState: initialState)
                }
            }))
            #expect(committed.consumedInput)
            #expect(hostText == committed.text)
            #expect(!hostText.hasSuffix(punctuation))
            #expect(hostText != reading)
            #expect(manager.convertTarget == punctuation)
            let marked = manager.getCurrentMarkedText(inputState: .composing)
            #expect(marked.map(\.content).joined() == punctuation)
            #expect(Array(marked).first?.focus == .unfocused)
            #expect(marked.selectionRange == NSRange(location: punctuation.utf16.count, length: 0))
            let (enterAction, enterCallback) = InputState.composing.event(eventCore: enter, userAction: .enter, inputLanguage: .japanese, liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false)
            guard case .commitMarkedText = enterAction, case .transition(.none) = enterCallback else {
                Issue.record("First Enter must commit punctuation")
                return
            }
            #expect(manager.commitMarkedText(inputState: .composing) == punctuation)
            #expect(manager.isEmpty)
            let (nextEnter, _) = InputState.none.event(eventCore: enter, userAction: .enter, inputLanguage: .japanese, liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false)
            guard case .fallthrough = nextEnter else {
                Issue.record("Second Enter must reach the host")
                return
            }
        }
        manager.insertAtCursorPosition("kyouhagakkouniikimasu", inputStyle: style)
        _ = try #require(manager.commitBeforeContinuingInput(inputState: .composing, pieces: pieces, inputStyle: style, commit: { _ in #expect(manager.isEmpty) }))
        manager.deleteBackwardFromCursorPosition()
        #expect(manager.isEmpty)
    }
    #expect(manager.commitBeforeContinuingInput(inputState: .none, pieces: [.character("、")], inputStyle: .direct, commit: { _ in Issue.record("Unexpected commit") }) == nil)
}

@MainActor
@Test func sentenceResizeAndCancellationKeepTheOriginalReading() throws {
    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    let reading = "きょうはがっこうにいきます"
    manager.insertAtCursorPosition(reading, inputStyle: .direct)
    manager.beginCandidateSelection(inputStyle: .direct)
    let rubyCount = try #require(manager.selectedCandidate?.rubyCount)
    try #require(rubyCount > 1)
    manager.editSegment(count: -1)
    #expect(manager.convertTarget == reading)
    #expect(manager.selectedCandidate?.rubyCount == rubyCount - 1)
    #expect(!manager.getCurrentMarkedText(inputState: .selecting).map(\.content).joined().isEmpty)
    manager.cancelSentenceConversion()
    manager.requestResettingSelection()
    #expect(manager.convertTarget == reading)
    manager.beginCandidateSelection(inputStyle: .direct)
    manager.deleteBackwardFromCursorPosition(skipUpdate: true)
    #expect(manager.convertTarget == String(reading.dropLast()))
    manager.insertAtCursorPosition(String(reading.suffix(1)), inputStyle: .direct)
    manager.beginCandidateSelection(inputStyle: .direct)
    let original = manager.getCurrentMarkedText(inputState: .selecting).map(\.content).joined()
    #expect(manager.commitMarkedText(inputState: .selecting) == original)
    #expect(manager.isEmpty)
}

// 同じ表記を返す経路でも、品詞境界がない場合がある。実ログの読みの並びを固定して検証する。
@Test func sentenceConversionPreservesAlignedEntriesWithoutClauseBoundaries() {
    let reading = "きょうはがっこうにいきます"
    // CID 10 は固定された Converter バージョンでは後置機能語。文節境界のない経路を再現する。
    let entries: [DicdataElement] = [
        .init(word: "今日", ruby: "キョウ", cid: 10, mid: 500, value: -5),
        .init(word: "は学校", ruby: "ハガッコウ", cid: 10, mid: 500, value: -5),
        .init(word: "に行きます", ruby: "ニイキマス", cid: 10, mid: 500, value: -5)
    ]
    let candidate = Candidate(text: "今日は学校に行きます", value: -15, composingCount: .surfaceCount(reading.count), lastMid: 500, data: entries)
    #expect(Candidate.makePrefixClauseCandidate(data: entries).data.count == entries.count)
    let parts = SegmentsManager.sentenceClauseCandidates(candidate, reading: reading)
    #expect(parts.map(\.text) == entries.map(\.word))
    #expect(parts.map(\.rubyCount) == [3, 5, 5])
    #expect(parts.map(\.text).joined() == candidate.text)
    #expect(parts.flatMap(\.data) == entries)

    var unmatched = candidate
    unmatched.text = "別の文章"
    #expect(SegmentsManager.sentenceClauseCandidates(unmatched, reading: reading) == [unmatched])
    var withAction = candidate
    withAction.actions = [.moveCursor(-1)]
    #expect(SegmentsManager.sentenceClauseCandidates(withAction, reading: reading) == [withAction])
    let single = Candidate(text: "学校", value: -5, composingCount: .surfaceCount(4), lastMid: 500, data: [
        .init(word: "学校", ruby: "ガッコウ", cid: 10, mid: 500, value: -5)
    ])
    #expect(SegmentsManager.sentenceClauseCandidates(single, reading: "がっこう") == [single])
}

@MainActor
@Test func residualRomanCorrectionContinuesToWholeSentenceCommit() throws {
    var context = SegmentsManager.Context(useZenzai: false)
    context.residualRomanCorrectionEnabled = true
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(), applicationDirectoryURL: directory,
        containerURL: nil, context: context
    )
    let style: InputStyle = .mapped(id: .defaultRomanToKana)
    let keys = "konkainokaishuuniyottetadashiikekkagazettaidektekurutoomoimasu"
    manager.insertAtCursorPosition(keys, inputStyle: style)
    let original = manager.convertTarget
    try #require(original.count > 32 && original.contains("k"))
    manager.beginCandidateSelection(inputStyle: style)
    #expect(manager.convertTarget == original)
    guard case .selecting(let choices, _) = manager.getCurrentCandidateWindow(inputState: .selecting) else {
        Issue.record("Expected whole-sentence candidates")
        return
    }
    // 変換器が訂正前の英字を既に解決する場合も、全文表示と確定は成立する。
    let marked = manager.getCurrentMarkedText(inputState: .selecting).map(\.content).joined()
    if marked.contains("k") || marked.contains("ｋ") {
        let correction = try #require(choices.firstIndex { candidate in
            candidate.rubyCount >= original.count - 1 && candidate.data.map(\.ruby).joined().toHiragana() == original.replacingOccurrences(of: "k", with: "")
        }, "Expected a whole-sentence residual-key deletion candidate")
        manager.requestSelectingRow(correction)
    }
    let corrected = manager.getCurrentMarkedText(inputState: .selecting).map(\.content).joined()
    #expect(!corrected.contains("k") && !corrected.contains("ｋ"))
    #expect(corrected.contains("絶対"))
    #expect(manager.convertTarget == original)
    manager.cancelSentenceConversion()
    manager.requestResettingSelection()
    #expect(manager.convertTarget == original)
    manager.beginCandidateSelection(inputStyle: style)
    let selected = manager.getCurrentMarkedText(inputState: .selecting).map(\.content).joined()
    let continued = try #require(manager.commitBeforeContinuingInput(inputState: .selecting, pieces: [.character("、")], inputStyle: style, commit: { _ in #expect(manager.isEmpty) }))
    #expect(continued.text == selected)
    #expect(continued.consumedInput)
    #expect(manager.convertTarget == "、")
    #expect(manager.commitMarkedText(inputState: .composing) == "、")
    #expect(manager.isEmpty)
}
