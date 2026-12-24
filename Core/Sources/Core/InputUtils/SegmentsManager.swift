import EfficientNGram
import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary

public final class SegmentsManager {
    private static let textReplacer = TextReplacer.withDefaultEmojiDictionary()

    public init(
        kanaKanjiConverter: KanaKanjiConverter,
        applicationDirectoryURL: URL,
        containerURL: URL?,
        context: Context = Context()
    ) {
        self.kanaKanjiConverter = kanaKanjiConverter
        self.conversionSessionID = kanaKanjiConverter.createSession()
        self.applicationDirectoryURL = applicationDirectoryURL
        self.containerURL = containerURL
        self.context = context
    }

    /// テストなどの設定注入のための型。外部には設定を露出させない。
    public struct Context {
        public init() {}
        public init(useZenzai: Bool, resourcesDirectoryURL: URL? = nil) {
            self.useZenzai = useZenzai
            self.resourcesDirectoryURL = resourcesDirectoryURL
        }

        var useZenzai: Bool = true
        var resourcesDirectoryURL: URL?
        // nilの場合は既存の入力訂正設定を参照する。テストでは設定を分離できる。
        var residualRomanCorrectionEnabled: Bool?
    }

    public weak var delegate: (any SegmentManagerDelegate)?
    private let kanaKanjiConverter: KanaKanjiConverter
    private let conversionSessionID: KanaKanjiConverter.ConversionSessionID

    deinit {
        self.kanaKanjiConverter.removeSession(self.conversionSessionID)
    }

    /// 辞書・モデルは共有し、変換中の状態は入力セッションごとに分離する。
    @MainActor
    private func withConverter<Result>(_ operation: (KanaKanjiConverter) -> Result) -> Result {
        do {
            return try self.kanaKanjiConverter.withSession(self.conversionSessionID) {
                operation(self.kanaKanjiConverter)
            }
        } catch {
            // このセッションを破棄するのは自分自身のdeinitだけ。
            preconditionFailure("SegmentsManager lost its conversion session: \(error)")
        }
    }
    private let applicationDirectoryURL: URL
    private let containerURL: URL?
    private let context: Context

    private var composingText: ComposingText = ComposingText()
    private var lastInputStyle: InputStyle = .direct

    private var liveConversionEnabled: Bool {
        Config.LiveConversion().value
    }
    private var zenzaiPersonalizationLevel: Config.ZenzaiPersonalizationLevel.Value {
        Config.ZenzaiPersonalizationLevel().value
    }
    private var rawCandidates: ConversionResult?
    // Tabで受理した表記または確定直後の句読点。次の入力まで未確定として保持する。
    private var heldCompositionText: String?

    // 表示用の候補だけを切り替え、元のキー列や読みは確定まで保持する。
    private struct CharacterTypeConversion {
        let function: UserAction.Function
        let cycle: Int
        let candidate: Candidate
    }

    private var characterTypeConversion: CharacterTypeConversion?

    public var hasCharacterTypeConversion: Bool {
        self.characterTypeConversion != nil
    }

    // 変換中も全文を未確定のまま保持する。文節移動でクライアントに確定しない。
    private struct SentenceClause {
        var length: Int
        var selected: Candidate
        var choices: [Candidate]
        var loaded: Bool
    }

    private struct SentenceConversion {
        var clauses: [SentenceClause]
        var focus = 0
        var residualCorrection: Candidate?
    }

    private var sentenceConversion: SentenceConversion?
    private var selectionIndex: Int?
    private var didExperienceSegmentEdition = false
    private var lastOperation: Operation = .other
    private var shouldShowCandidateWindow = false

    private var isShowingAdditionalCandidates = false
    private var additionalCandidates: [CandidatePresentation] = []
    private var showingAdditionalCandidateCount = 0
    private var isFixingAdditionalCandidateTop = false

    private var shouldShowDebugCandidateWindow: Bool = false
    private var debugCandidates: [Candidate] = []

    private var replaceSuggestions: [Candidate] = []
    private var suggestSelectionIndex: Int?
    private var backspaceAdjustedPredictionCandidate: PredictionCandidate?
    private var backspaceTypoCorrectionLock: BackspaceTypoCorrectionLock?
    private var typingCorrectionTarget: String?
    private var typingCorrectionCandidates: [Candidate] = []
    private var typingCorrectionInsertionIndex = 1

    public struct PredictionCandidate: Sendable, Equatable {
        public var displayText: String
        public var appendText: String
        public var deleteCount: Int = 0
    }

    struct BackspaceTypoCorrectionLock: Sendable {
        var displayText: String
        var targetReading: String
    }

    public func makeCandidatePresentations(_ candidates: [Candidate]) -> [CandidatePresentation] {
        let additionalPresentations = self.additionalCandidatePresentationsForSelectionIndex
        return candidates.indices.map { index in
            if index < additionalPresentations.count {
                return .init(candidate: candidates[index], displayContext: additionalPresentations[index].displayContext)
            }
            return .init(candidate: candidates[index])
        }
    }

    private lazy var zenzaiPersonalizationMode: ConvertRequestOptions.ZenzaiMode.PersonalizationMode? = self.getZenzaiPersonalizationMode()

    private func getZenzaiPersonalizationMode() -> ConvertRequestOptions.ZenzaiMode.PersonalizationMode? {
        let alpha = self.zenzaiPersonalizationLevel.alpha
        // オフなので。
        if alpha == 0 {
            return nil
        }
        guard let containerURL else {
            self.appendDebugMessage("❌ Failed to get container URL.")
            return nil
        }

        let base = self.resourcesDirectoryURL.appendingPathComponent("lm", isDirectory: false).path
        let personal = containerURL.appendingPathComponent("Library/Application Support/p13n_v1").path + "/lm"
        // check personal lm existence
        guard [
            FileManager.default.fileExists(atPath: personal + "_c_abc.marisa"),
            FileManager.default.fileExists(atPath: personal + "_r_xbx.marisa"),
            FileManager.default.fileExists(atPath: personal + "_u_abx.marisa"),
            FileManager.default.fileExists(atPath: personal + "_u_xbc.marisa")
        ].allSatisfy(\.self) else {
            self.appendDebugMessage("❌ Seems like there is missing marisa file for prefix \(personal)")
            return nil
        }

        return .init(baseNgramLanguageModel: base, personalNgramLanguageModel: personal, alpha: alpha)
    }

    private enum Operation: Sendable {
        case insert
        case delete
        case editSegment
        case other
    }

    private enum ContextLength {
        static let conversion = 30
    }

    public func appendDebugMessage(_ string: String) {
        self.debugCandidates.insert(
            Candidate(
                text: string.replacingOccurrences(of: "\n", with: "\\n"),
                value: 0,
                composingCount: .surfaceCount(0),
                lastMid: 0,
                data: []
            ),
            at: 0
        )
        while self.debugCandidates.count > 100 {
            self.debugCandidates.removeLast()
        }
    }

    private func zenzaiMode(
        leftSideContext: String?,
        rightSideContext: String?,
        requestRichCandidates: Bool
    ) -> ConvertRequestOptions.ZenzaiMode {
        if !self.context.useZenzai {
            return .off
        }
        return .on(
            weight: self.resourcesDirectoryURL.appendingPathComponent("ggml-model-Q5_K_M.gguf", isDirectory: false),
            inferenceLimit: Config.ZenzaiInferenceLimit().value,
            requestRichCandidates: requestRichCandidates,
            personalizationMode: self.zenzaiPersonalizationMode,
            versionDependentMode: .v3(
                .init(
                    profile: Config.ZenzaiProfile().value,
                    leftSideContext: leftSideContext,
                    rightSideContext: rightSideContext,
                    enableAlignmentSeparator: true,
                    )
            )
        )
    }

    private var resourcesDirectoryURL: URL {
        if let resourcesDirectoryURL = self.context.resourcesDirectoryURL {
            return resourcesDirectoryURL
        }
        if let resourceURL = Bundle.main.resourceURL {
            return resourceURL
        }
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
    }

    private var metadata: ConvertRequestOptions.Metadata {
        if let tag = PackageMetadata.gitTag {
            .init(versionString: "azooKey on macOS (\(tag))")
        } else if let commit = PackageMetadata.gitCommit {
            .init(versionString: "azooKey on macOS (\(commit.prefix(7)))")
        } else {
            .init(versionString: "azooKey on macOS (unknown version)")
        }
    }

    private func options(
        leftSideContext: String?,
        rightSideContext: String?,
        requestRichCandidates: Bool,
        requireJapanesePrediction: ConvertRequestOptions.PredictionMode,
        requireEnglishPrediction: ConvertRequestOptions.PredictionMode
    ) -> ConvertRequestOptions {
        .init(
            requireJapanesePrediction: requireJapanesePrediction,
            requireEnglishPrediction: requireEnglishPrediction,
            keyboardLanguage: .ja_JP,
            englishCandidateInRoman2KanaInput: false,
            fullWidthRomanCandidate: true,
            learningType: Config.Learning().value.learningType,
            memoryDirectoryURL: self.azooKeyMemoryDir,
            sharedContainerURL: CompiledUserDictionaryStore.directoryURL(memoryDirectoryURL: self.azooKeyMemoryDir),
            textReplacer: Self.textReplacer,
            specialCandidateProviders: KanaKanjiConverter.defaultSpecialCandidateProviders,
            zenzaiMode: self.zenzaiMode(
                leftSideContext: leftSideContext,
                rightSideContext: rightSideContext,
                requestRichCandidates: requestRichCandidates
            ),
            experimentalZenzaiPredictiveInput: true,
            typoCorrectionMode: .automatic,
            metadata: self.metadata
        )
    }

    public var azooKeyMemoryDir: URL {
        self.applicationDirectoryURL
    }

    public var downloadedInputN5LMDir: URL {
        DebugTypoCorrectionWeights.modelDirectoryURL(
            azooKeyApplicationSupportDirectoryURL: self.applicationDirectoryURL.deletingLastPathComponent()
        )
    }

    @MainActor
    public func activate() {
        self.zenzaiPersonalizationMode = self.getZenzaiPersonalizationMode()
    }

    @MainActor
    public func reloadUserDictionary() {
        self.withConverter { converter in
            converter.updateUserDictionaryURL(
                CompiledUserDictionaryStore.directoryURL(memoryDirectoryURL: self.azooKeyMemoryDir),
                forceReload: true
            )
        }
    }

    @MainActor
    public func resetLearningData() {
        self.withConverter { $0.resetMemory() }
    }

    @MainActor
    public func deactivate(flushLearningData: Bool = true) {
        // 入力セッションはウィンドウを切り替えても存続するため、未確定入力を保持する。
        if flushLearningData {
            self.withConverter { $0.commitUpdateLearningData() }
        }
    }

    @MainActor
    /// この入力を打ち切る
    public func stopComposition() {
        self.cancelSentenceConversion()
        self.heldCompositionText = nil
        self.clearTypingCorrection()
        self.composingText.stopComposition()
        self.withConverter { $0.stopComposition() }
        self.rawCandidates = nil
        self.didExperienceSegmentEdition = false
        self.lastOperation = .other
        self.shouldShowCandidateWindow = false
        self.selectionIndex = nil
        self.resetAdditionalCandidates()
        self.backspaceAdjustedPredictionCandidate = nil
        self.backspaceTypoCorrectionLock = nil
        self.lastInputStyle = .direct
    }

    @MainActor
    /// 日本語入力自体をやめる
    public func stopJapaneseInput() {
        self.cancelSentenceConversion()
        self.heldCompositionText = nil
        self.clearTypingCorrection()
        self.rawCandidates = nil
        self.didExperienceSegmentEdition = false
        self.lastOperation = .other
        self.withConverter { $0.commitUpdateLearningData() }
        self.shouldShowCandidateWindow = false
        self.selectionIndex = nil
        self.resetAdditionalCandidates()
        self.backspaceAdjustedPredictionCandidate = nil
        self.backspaceTypoCorrectionLock = nil
        self.lastInputStyle = .direct
    }

    /// 変換キーを押したタイミングで入力の区切りを示す
    @MainActor
    public func insertCompositionSeparator(inputStyle: InputStyle, skipUpdate: Bool = false) {
        self.characterTypeConversion = nil
        self.heldCompositionText = nil
        guard self.composingText.input.last?.piece != .compositionSeparator else {
            // すでに末尾がcompositionSeparatorの場合は何もしない
            return
        }
        self.lastInputStyle = inputStyle
        self.composingText.insertAtCursorPosition([.init(piece: .compositionSeparator, inputStyle: inputStyle)])
        if self.typingCorrectionTarget != self.convertTarget {
            self.clearTypingCorrection()
        }
        self.lastOperation = .insert
        if !skipUpdate {
            self.updateRawCandidate()
        }
    }

    @MainActor
    public func insertAtCursorPosition(_ string: String, inputStyle: InputStyle, skipUpdate: Bool = false) {
        self.cancelSentenceConversion()
        self.heldCompositionText = nil
        self.clearTypingCorrection()
        self.lastInputStyle = inputStyle
        self.composingText.insertAtCursorPosition(string, inputStyle: inputStyle)
        self.lastOperation = .insert
        if skipUpdate {
            return
        }
        // ライブ変換がオフの場合は変換候補ウィンドウを出したい
        self.shouldShowCandidateWindow = !self.liveConversionEnabled
        self.updateRawCandidate()
    }

    @MainActor
    public func insertAtCursorPosition(pieces: [InputPiece], inputStyle: InputStyle, skipUpdate: Bool = false) {
        self.cancelSentenceConversion()
        self.heldCompositionText = nil
        self.clearTypingCorrection()
        self.lastInputStyle = inputStyle
        self.composingText.insertAtCursorPosition(pieces.map { .init(piece: $0, inputStyle: inputStyle) })
        self.lastOperation = .insert
        if skipUpdate {
            return
        }
        // ライブ変換がオフの場合は変換候補ウィンドウを出したい
        self.shouldShowCandidateWindow = !self.liveConversionEnabled
        self.updateRawCandidate()
    }

    @MainActor
    public func editSegment(count: Int) {
        if self.sentenceConversion != nil {
            self.resizeSentenceClause(by: count)
            return
        }
        self.heldCompositionText = nil
        // 現在選ばれているprefix candidateが存在する場合、まずそれに合わせてカーソルを移動する
        if let selectionIndex, let candidates, candidates.indices.contains(selectionIndex) {
            var afterComposingText = self.composingText
            afterComposingText.prefixComplete(composingCount: candidates[selectionIndex].composingCount)
            let prefixCount = self.composingText.convertTarget.count - afterComposingText.convertTarget.count
            _ = self.composingText.moveCursorFromCursorPosition(count: -self.composingText.convertTargetCursorPosition + prefixCount)
        }
        if count > 0 {
            if self.composingText.isAtEndIndex && !self.didExperienceSegmentEdition {
                // 現在のカーソルが右端にある場合、左端の次に移動する
                _ = self.composingText.moveCursorFromCursorPosition(count: -self.composingText.convertTargetCursorPosition + count)
            } else {
                // それ以外の場合、右に広げる
                _ = self.composingText.moveCursorFromCursorPosition(count: count)
            }
        } else {
            _ = self.composingText.moveCursorFromCursorPosition(count: count)
        }
        if self.composingText.isAtStartIndex {
            // 最初にある場合は一つ右に進める
            _ = self.composingText.moveCursorFromCursorPosition(count: 1)
        }
        self.clearTypingCorrection()
        self.lastOperation = .editSegment
        self.didExperienceSegmentEdition = true
        self.shouldShowCandidateWindow = true
        self.selectionIndex = nil
        self.updateRawCandidate()
    }

    @MainActor
    public func deleteBackwardFromCursorPosition(count: Int = 1, skipUpdate: Bool = false) {
        self.cancelSentenceConversion()
        self.heldCompositionText = nil
        self.clearTypingCorrection()
        var previousComposingText = self.composingText.prefixToCursorPosition()
        if !self.composingText.isAtEndIndex {
            // 右端に持っていく
            _ = self.composingText.moveCursorFromCursorPosition(count: self.composingText.convertTarget.count - self.composingText.convertTargetCursorPosition)
            // 一度segmentの編集状態もリセットにする
            self.didExperienceSegmentEdition = false
            previousComposingText = self.composingText.prefixToCursorPosition()
        }
        self.composingText.deleteBackwardFromCursorPosition(count: count)
        self.lastOperation = .delete
        if skipUpdate {
            return
        }
        // ライブ変換がオフの場合は変換候補ウィンドウを出したい
        self.shouldShowCandidateWindow = !self.liveConversionEnabled
        self.updateRawCandidate()
        guard Config.DebugTypoCorrection().value,
              count == 1,
              DebugTypoCorrectionWeights.canReadRequiredWeightFiles(modelDirectoryURL: self.downloadedInputN5LMDir) else {
            self.backspaceAdjustedPredictionCandidate = nil
            self.backspaceTypoCorrectionLock = nil
            return
        }
        let currentConvertTarget = self.composingText.convertTarget
        if let lock = self.backspaceTypoCorrectionLock {
            self.backspaceAdjustedPredictionCandidate = Self.makeBackspaceTypoCorrectionPredictionCandidate(
                currentConvertTarget: currentConvertTarget,
                targetReading: lock.targetReading,
                displayText: lock.displayText
            )
            if self.backspaceAdjustedPredictionCandidate == nil {
                self.backspaceTypoCorrectionLock = nil
            }
            return
        }
        self.backspaceTypoCorrectionLock = self.lmBasedBackspaceTypoCorrectionLock(previousComposingText: previousComposingText)
        if let lock = self.backspaceTypoCorrectionLock {
            self.backspaceAdjustedPredictionCandidate = Self.makeBackspaceTypoCorrectionPredictionCandidate(
                currentConvertTarget: currentConvertTarget,
                targetReading: lock.targetReading,
                displayText: lock.displayText
            )
        } else {
            self.backspaceAdjustedPredictionCandidate = nil
        }
    }

    @MainActor
    public func forgetMemory() {
        if !self.hasCharacterTypeConversion, let selectedCandidate {
            self.withConverter { $0.forgetMemory(selectedCandidate) }
            self.appendDebugMessage("\(#function): forget \(selectedCandidate.data.map {$0.word})")
        }
    }

    private var candidates: [Candidate]? {
        guard let rawCandidates = self.rawCandidatesList else {
            return self.isShowingAdditionalCandidates
                ? self.additionalCandidatesForSelectionIndex
                : nil
        }
        return self.isShowingAdditionalCandidates
            ? self.additionalCandidatesForSelectionIndex + rawCandidates
            : rawCandidates
    }

    private var ordinaryCandidatesList: [Candidate]? {
        guard let rawCandidates else {
            return nil
        }
        if !self.didExperienceSegmentEdition {
            if rawCandidates.firstClauseResults.contains(where: { self.composingText.isWholeComposingText(composingCount: $0.composingCount) }) {
                // firstClauseCandidateがmainResultsと同じサイズの場合は、何もしない方が良い
                return rawCandidates.mainResults
            } else {
                // 変換範囲がエディットされていない場合
                let seenAsFirstClauseResults = rawCandidates.firstClauseResults.mapSet(transform: \.text)
                return rawCandidates.firstClauseResults + rawCandidates.mainResults.filter {
                    !seenAsFirstClauseResults.contains($0.text)
                }
            }
        } else {
            return rawCandidates.mainResults
        }
    }

    private var rawCandidatesList: [Candidate]? {
        let ordinary: [Candidate]? = if let sentence = self.sentenceConversion {
            if sentence.focus == 0, let correction = sentence.residualCorrection {
                Self.mergeTypingCorrectionCandidates(ordinary: sentence.clauses[0].choices, corrected: [correction], insertionIndex: 1)
            } else {
                sentence.clauses[sentence.focus].choices
            }
        } else {
            self.ordinaryCandidatesList
        }
        guard let ordinary else {
            return nil
        }
        guard self.typingCorrectionTarget == self.convertTarget, Config.DebugTypoCorrection().value,
              !self.didExperienceSegmentEdition, (self.sentenceConversion?.focus ?? 0) == 0 else {
            return ordinary
        }
        let corrected = self.typingCorrectionCandidates.map { candidate in
            var candidate = candidate
            candidate.composingCount = .inputCount(self.composingText.input.count)
            return candidate
        }
        return Self.mergeTypingCorrectionCandidates(ordinary: ordinary, corrected: corrected, insertionIndex: self.typingCorrectionInsertionIndex)
    }

    static func mergeTypingCorrectionCandidates(ordinary: [Candidate], corrected: [Candidate], insertionIndex: Int) -> [Candidate] {
        var seen = Set(ordinary.map(\.text))
        let additions = corrected.filter { $0.inputable && seen.insert($0.text).inserted }.prefix(1)
        let index = min(max(1, insertionIndex), ordinary.count)
        return Array(ordinary.prefix(index)) + additions + ordinary.dropFirst(index)
    }

    private var candidateOffsetByAdditionalCandidates: Int {
        self.isShowingAdditionalCandidates ? self.showingAdditionalCandidateCount : 0
    }

    private var additionalCandidatesForSelectionIndex: [Candidate] {
        self.additionalCandidatePresentationsForSelectionIndex.map(\.candidate)
    }

    private var additionalCandidatePresentationsForSelectionIndex: [CandidatePresentation] {
        guard self.isShowingAdditionalCandidates else {
            return []
        }
        guard self.candidateOffsetByAdditionalCandidates > 0 else {
            return []
        }
        return Array(self.additionalCandidates.suffix(self.candidateOffsetByAdditionalCandidates))
    }

    public var convertTarget: String {
        self.composingText.convertTarget
    }

    public var isEmpty: Bool {
        self.composingText.isEmpty
    }

    public func getCleanLeftSideContext(maxCount: Int) -> String? {
        self.delegate?.getLeftSideContext(maxCount: maxCount).map {
            var last = $0.split(separator: "\n", omittingEmptySubsequences: false).last ?? $0[...]
            // 前方の空白を削除する
            while last.first?.isWhitespace ?? false {
                last = last.dropFirst()
            }
            return String(last)
        }
    }

    public func getCleanRightSideContext(maxCount: Int) -> String? {
        self.delegate?.getRightSideContext(maxCount: maxCount).map {
            var first = $0.split(separator: "\n", omittingEmptySubsequences: false).first ?? $0[...]
            // 後方の空白を削除する
            while first.last?.isWhitespace ?? false {
                first = first.dropLast()
            }
            return String(first)
        }
    }

    /// Updates the `self.rawCandidates` based on the current input context.
    ///
    /// This function is responsible for handling candidate conversion,
    /// taking into account partial confirmations and optionally fetching rich candidates.
    /// It also allows an override for the left-side context when necessary.
    ///
    /// - Parameters:
    ///   - requestRichCandidates: A Boolean flag indicating whether to fetch rich candidates (default is `false`). Generating rich candidates takes longer time.
    ///   - forcedLeftSideContext: An optional string that overrides the left-side context (default is `nil`).
    ///
    /// - Note:
    ///   This function is executed on the `@MainActor` to ensure UI consistency.
    @MainActor private func updateRawCandidate(
        requestRichCandidates: Bool = false,
        forcedLeftSideContext: String? = nil,
        forcedRightSideContext: String? = nil,
        allowPrediction: Bool = true
    ) {
        if self.lastOperation != .delete {
            self.backspaceAdjustedPredictionCandidate = nil
            self.backspaceTypoCorrectionLock = nil
        }
        self.resetAdditionalCandidates()
        // 不要
        if composingText.isEmpty {
            self.rawCandidates = nil
            self.withConverter { $0.stopComposition() }
            return
        }
        /// 日付・時刻変換を事前に入れておく
        let dynamicShortcuts: [DicdataElement] =
            [
                ("M/d", -18, DateTemplateLiteral.CalendarType.western),
                ("yyyy/MM/dd", -18.1, .western),
                ("yyyy-MM-dd", -18.2, .western),
                ("M月d日（E）", -18.3, .western),
                ("yyyy年M月d日", -18.4, .western),
                ("Gyyyy年M月d日", -18.5, .japanese),
                ("E曜日", -18.6, .western)
            ].flatMap { (format, value: PValue, type) in
                [
                    .init(word: DateTemplateLiteral(format: format, type: type, language: .japanese, delta: "-2", deltaUnit: 60 * 60 * 24).export(), ruby: "オトトイ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value),
                    .init(word: DateTemplateLiteral(format: format, type: type, language: .japanese, delta: "-1", deltaUnit: 60 * 60 * 24).export(), ruby: "キノウ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value),
                    .init(word: DateTemplateLiteral(format: format, type: type, language: .japanese, delta: "0", deltaUnit: 1).export(), ruby: "キョウ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value),
                    .init(word: DateTemplateLiteral(format: format, type: type, language: .japanese, delta: "1", deltaUnit: 60 * 60 * 24).export(), ruby: "アシタ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value),
                    .init(word: DateTemplateLiteral(format: format, type: type, language: .japanese, delta: "2", deltaUnit: 60 * 60 * 24).export(), ruby: "アサッテ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: value)
                ]
            } + [
                // 月
                .init(word: DateTemplateLiteral(format: "MM月", type: .western, language: .japanese, delta: "0", deltaUnit: 1).export(), ruby: "コンゲツ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -18),
                // 年
                .init(word: DateTemplateLiteral(format: "yyyy年", type: .western, language: .japanese, delta: "0", deltaUnit: 1).export(), ruby: "コトシ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -18),
                .init(word: DateTemplateLiteral(format: "Gyyyy年", type: .japanese, language: .japanese, delta: "0", deltaUnit: 1).export(), ruby: "コトシ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -18.1),
                // 時刻
                .init(word: DateTemplateLiteral(format: "HH:mm", type: .western, language: .japanese, delta: "0", deltaUnit: 1).export(), ruby: "イマ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -18),
                .init(word: DateTemplateLiteral(format: "HH時mm分", type: .western, language: .japanese, delta: "0", deltaUnit: 1).export(), ruby: "イマ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -18.1),
                .init(word: DateTemplateLiteral(format: "aK時mm分", type: .western, language: .japanese, delta: "0", deltaUnit: 1).export(), ruby: "イマ", cid: CIDData.固有名詞.cid, mid: MIDData.一般.mid, value: -18.2)
            ]

        self.withConverter { $0.importDynamicUserDictionary([], shortcuts: dynamicShortcuts) }

        let leftSideContext = forcedLeftSideContext ?? self.getCleanLeftSideContext(maxCount: ContextLength.conversion)
        let rightSideContext = forcedRightSideContext ?? self.getCleanRightSideContext(maxCount: ContextLength.conversion)
        let result = self.withConverter { converter in
            converter.requestCandidates(
                self.composingText,
                options: options(
                    leftSideContext: leftSideContext,
                    rightSideContext: rightSideContext,
                    requestRichCandidates: requestRichCandidates,
                    requireJapanesePrediction: allowPrediction && Config.DebugPredictiveTyping().value ? .manualMix : .disabled,
                    requireEnglishPrediction: allowPrediction && Config.DebugPredictiveTyping().value ? .manualMix : .disabled
                )
            )
        }
        self.rawCandidates = result
    }

    @MainActor public func update(requestRichCandidates: Bool) {
        self.updateRawCandidate(requestRichCandidates: requestRichCandidates)
        self.shouldShowCandidateWindow = true
    }

    @MainActor
    public func beginCandidateSelection(inputStyle: InputStyle) {
        self.insertCompositionSeparator(inputStyle: inputStyle, skipUpdate: true)
        self.updateRawCandidate(requestRichCandidates: true, allowPrediction: false)
        self.shouldShowCandidateWindow = true
        self.requestResettingSelection()
        self.startSentenceConversion()
        self.requestSelectingRow(0)
    }

    // 既存エンジンの文節境界を優先し、元の全文候補の表記を変えない。
    static func sentenceClauseCandidates(_ candidate: Candidate, reading: String) -> [Candidate] {
        guard candidate.actions.isEmpty,
              candidate.data.map(\.ruby).joined().toKatakana() == reading.toKatakana() else {
            return [candidate]
        }
        var remaining = candidate.data[...]
        var clauses: [Candidate] = []
        while !remaining.isEmpty {
            var prefix = Candidate.makePrefixClauseCandidate(data: remaining)
            guard !prefix.data.isEmpty, prefix.rubyCount > 0 else {
                break
            }
            prefix.parseTemplate()
            prefix.isLearningTarget = candidate.isLearningTarget && prefix.isLearningTarget
            clauses.append(prefix)
            remaining = remaining.dropFirst(prefix.data.count)
        }
        if remaining.isEmpty, clauses.count > 1,
           clauses.reduce(0, { $0 + $1.rubyCount }) == reading.count,
           clauses.map(\.text).joined() == candidate.text {
            return clauses
        }
        // 文節境界が得られない複数辞書要素の候補では、元の読みと表記に
        // 完全に対応する要素境界を選択単位とする。別の候補への差し替えはしない。
        return Self.alignedSentenceEntries(candidate, reading: reading)
    }

    private static func alignedSentenceEntries(_ candidate: Candidate, reading: String) -> [Candidate] {
        guard candidate.data.count > 1,
              candidate.data.allSatisfy({ !$0.ruby.isEmpty && !$0.word.isEmpty }),
              candidate.rubyCount == reading.count,
              candidate.data.map(\.word).joined() == candidate.text else {
            return [candidate]
        }
        return candidate.data.map { entry in
            Candidate(
                text: entry.word, value: entry.value(), composingCount: .surfaceCount(entry.ruby.count),
                lastMid: entry.mid, data: [entry], isLearningTarget: candidate.isLearningTarget
            )
        }
    }

    private static func splitSentenceCandidate(_ candidate: Candidate, reading: String) -> [SentenceClause] {
        let parts = Self.sentenceClauseCandidates(candidate, reading: reading)
        return parts.map { part in
            SentenceClause(length: parts.count == 1 ? reading.count : part.rubyCount, selected: part, choices: [part], loaded: false)
        }
    }

    @MainActor
    private func startSentenceConversion() {
        let reading = self.convertTarget
        guard !reading.isEmpty else {
            return
        }
        let full = (self.rawCandidates?.mainResults ?? []).filter {
            $0.inputable && self.composingText.isWholeComposingText(composingCount: $0.composingCount)
        }
        let first = full.first ?? Self.literalCandidate(for: self.composingText)
        let residual = self.residualRomanCorrection(for: first)
        // 訂正候補は原文と読みの長さが異なることがある。全文候補として扱い、
        // 元の入力は変更しない（Esc、元候補への切替、文節長の再調整を可能にする）。
        if let residual, residual.automatic {
            let choices = Self.uniqueChoices(first: residual.candidate, alternatives: full + [first, Self.literalCandidate(for: self.composingText)])
            self.sentenceConversion = .init(clauses: [
                .init(length: reading.count, selected: residual.candidate, choices: choices, loaded: true)
            ], residualCorrection: residual.candidate)
            return
        }
        var clauses = Self.splitSentenceCandidate(first, reading: reading)
        if clauses.count == 1 {
            clauses[0].choices = full.isEmpty ? [first] : full
        } else {
            let firstLength = clauses[0].length
            let alternatives = (self.rawCandidates?.firstClauseResults ?? []).filter {
                $0.inputable && self.consumedSurfaceCount($0) == firstLength
            }
            // mainResults の第一候補の文節長と firstClauseResults の長さは必ずしも一致しない。
            let input = self.sentenceInput(start: 0, length: firstLength)
            let left = self.getCleanLeftSideContext(maxCount: ContextLength.conversion) ?? ""
            let right = clauses.dropFirst().map(\.selected.text).joined() + (self.getCleanRightSideContext(maxCount: ContextLength.conversion) ?? "")
            let choices = self.sentenceChoices(for: input, left: left, right: right)
            clauses[0].choices = Self.uniqueChoices(first: clauses[0].selected, alternatives: alternatives + choices)
        }
        clauses[0].loaded = true
        self.sentenceConversion = .init(clauses: clauses, residualCorrection: residual?.candidate)
    }

    @MainActor
    private func residualRomanCorrection(for first: Candidate) -> ResidualRomanEdits.Choice? {
        guard self.context.residualRomanCorrectionEnabled ?? Config.DebugTypoCorrection().value,
              !self.didExperienceSegmentEdition,
              let proposal = ResidualRomanEdits.proposal(self.composingText),
              first.text.applyingTransform(.fullwidthToHalfwidth, reverse: false)?.contains(proposal.residue) == true else {
            return nil
        }
        let requestOptions = self.options(
            leftSideContext: self.getCleanLeftSideContext(maxCount: ContextLength.conversion),
            rightSideContext: self.getCleanRightSideContext(maxCount: ContextLength.conversion),
            requestRichCandidates: false, requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled
        )
        return Self.selectResidualRomanCorrection(converter: self.kanaKanjiConverter, original: self.composingText, options: requestOptions, proposal: proposal)
    }

    // 同一の辞書スコアで比較する。打鍵ごとの追加推論、モデル取得、学習は行わない。
    @MainActor
    static func selectResidualRomanCorrection(
        converter: KanaKanjiConverter, original: ComposingText,
        options: ConvertRequestOptions, proposal: ResidualRomanEdits.Proposal
    ) -> ResidualRomanEdits.Choice? {
        var dictionaryOptions = options
        dictionaryOptions.zenzaiMode = .off
        dictionaryOptions.N_best = 5
        dictionaryOptions.requireJapanesePrediction = .disabled
        dictionaryOptions.requireEnglishPrediction = .disabled
        dictionaryOptions.typoCorrectionMode = .disabled
        dictionaryOptions.experimentalZenzaiPredictiveInput = false
        func dictionaryCandidate(for input: ComposingText) -> Candidate? {
            let session = converter.createSession()
            defer { converter.removeSession(session) }
            let reading = input.convertTarget.toKatakana()
            let result = try? converter.withSession(session) {
                converter.requestCandidates(input, options: dictionaryOptions)
            }
            return result?.mainResults.first {
                $0.inputable && !$0.data.isEmpty && $0.actions.isEmpty && $0.value.isFinite
                    && input.isWholeComposingText(composingCount: $0.composingCount)
                    && $0.data.map(\.ruby).joined().toKatakana() == reading
                    && $0.data.map(\.word).joined() == $0.text
                    && ($0.data.count > 1 || $0.text.toKatakana() != reading)
            }
        }
        // 訂正前後を同じ直接入力表現にして、ローマ字表固有の候補や末尾EOTの影響を除く。
        var originalReading = ComposingText()
        originalReading.insertAtCursorPosition(original.convertTarget, inputStyle: .direct)
        let ordinary = dictionaryCandidate(for: originalReading)
        let alternatives = proposal.readings.compactMap { reading -> Candidate? in
            var input = ComposingText()
            input.insertAtCursorPosition(reading, inputStyle: .direct)
            guard var candidate = dictionaryCandidate(for: input),
                  let halfwidth = candidate.text.applyingTransform(.fullwidthToHalfwidth, reverse: false),
                  !halfwidth.unicodeScalars.contains(where: { $0.isASCII && CharacterSet.letters.contains($0) }) else {
                return nil
            }
            candidate.composingCount = .inputCount(original.input.count)
            candidate.isLearningTarget = false
            return candidate
        }
        return ResidualRomanEdits.choose(original: ordinary, originalLength: original.convertTarget.count, alternatives: alternatives, allowsAutomatic: proposal.allowsAutomatic)
    }

    private func consumedSurfaceCount(_ candidate: Candidate) -> Int {
        var remaining = self.composingText
        remaining.prefixComplete(composingCount: candidate.composingCount)
        return self.convertTarget.count - remaining.convertTarget.count
    }

    private static func literalCandidate(for input: ComposingText) -> Candidate {
        .init(text: input.convertTarget, value: 0, composingCount: .inputCount(input.input.count), lastMid: 0, data: [], isLearningTarget: false)
    }

    private static func uniqueChoices(first: Candidate, alternatives: [Candidate]) -> [Candidate] {
        var seen = Set([first.text])
        return [first] + alternatives.filter { $0.inputable && seen.insert($0.text).inserted }
    }

    private func sentenceInput(start: Int, length: Int) -> ComposingText {
        guard length > 0 else {
            return ComposingText()
        }
        var input = self.composingText
        _ = input.moveCursorFromCursorPosition(count: input.convertTarget.count - input.convertTargetCursorPosition)
        if start > 0 {
            input.prefixComplete(composingCount: .surfaceCount(start))
        }
        _ = input.moveCursorFromCursorPosition(count: length - input.convertTargetCursorPosition)
        return input.prefixToCursorPosition()
    }

    private func focusedSentenceInput() -> ComposingText? {
        guard let sentence = self.sentenceConversion else {
            return nil
        }
        if self.wholeSentenceCorrection(self.currentSentenceCandidate(in: sentence), in: sentence) {
            return self.composingText
        }
        let start = sentence.clauses.prefix(sentence.focus).reduce(0) { $0 + $1.length }
        return self.sentenceInput(start: start, length: sentence.clauses[sentence.focus].length)
    }

    @MainActor
    private func sentenceChoices(for input: ComposingText, left: String, right: String) -> [Candidate] {
        let session = self.kanaKanjiConverter.createSession()
        defer { self.kanaKanjiConverter.removeSession(session) }
        var options = self.options(
            leftSideContext: left, rightSideContext: right, requestRichCandidates: false,
            requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled
        )
        // 全文の初期候補は既存のZenzai変換を保持する。文節の代替候補は辞書から取得し、再推論を避ける。
        options.zenzaiMode = .off
        let result = try? self.kanaKanjiConverter.withSession(session) {
            self.kanaKanjiConverter.requestCandidates(input, options: options)
        }
        return (result?.mainResults ?? []).filter {
            $0.inputable && input.isWholeComposingText(composingCount: $0.composingCount)
        }
    }

    private func wholeSentenceCorrection(_ candidate: Candidate, in sentence: SentenceConversion) -> Bool {
        sentence.clauses.count > 1 && sentence.focus == 0
            && (sentence.residualCorrection == candidate || self.typingCorrectionCandidates.contains(where: { $0.text == candidate.text }))
            && candidate.composingCount == .inputCount(self.composingText.input.count)
    }

    private func currentSentenceCandidate(in sentence: SentenceConversion) -> Candidate {
        if let conversion = self.characterTypeConversion {
            return conversion.candidate
        }
        if let candidates = self.candidates, !candidates.isEmpty {
            let index = min(max(0, self.selectionIndex ?? 0), candidates.count - 1)
            return candidates[index]
        }
        return sentence.clauses[sentence.focus].selected
    }

    private func saveSentenceSelection(_ sentence: inout SentenceConversion) -> Bool {
        let candidate = self.currentSentenceCandidate(in: sentence)
        guard !self.wholeSentenceCorrection(candidate, in: sentence) else {
            return false
        }
        sentence.clauses[sentence.focus].selected = candidate
        if !sentence.clauses[sentence.focus].choices.contains(candidate) {
            if self.hasCharacterTypeConversion {
                // 通常候補の順序を変えずに、移動後も選んだ表記を復元できるようにする。
                sentence.clauses[sentence.focus].choices.append(candidate)
            } else {
                sentence.clauses[sentence.focus].choices.insert(candidate, at: 0)
            }
        }
        return true
    }

    @MainActor
    public func moveSentenceFocus(by count: Int) {
        guard var sentence = self.sentenceConversion else {
            return
        }
        let next = min(max(0, sentence.focus + count), sentence.clauses.count - 1)
        guard next != sentence.focus, self.saveSentenceSelection(&sentence) else {
            return
        }
        self.characterTypeConversion = nil
        sentence.focus = next
        if !sentence.clauses[next].loaded {
            let start = sentence.clauses.prefix(next).reduce(0) { $0 + $1.length }
            let input = self.sentenceInput(start: start, length: sentence.clauses[next].length)
            let left = (self.getCleanLeftSideContext(maxCount: ContextLength.conversion) ?? "") + sentence.clauses.prefix(next).map(\.selected.text).joined()
            let right = sentence.clauses.dropFirst(next + 1).map(\.selected.text).joined() + (self.getCleanRightSideContext(maxCount: ContextLength.conversion) ?? "")
            let choices = self.sentenceChoices(for: input, left: left, right: right)
            sentence.clauses[next].choices = Self.uniqueChoices(first: sentence.clauses[next].selected, alternatives: choices)
            sentence.clauses[next].loaded = true
        }
        self.resetAdditionalCandidates()
        self.sentenceConversion = sentence
        self.selectionIndex = self.candidates?.firstIndex(of: sentence.clauses[next].selected) ?? 0
    }

    @MainActor
    private func resizeSentenceClause(by count: Int) {
        guard var sentence = self.sentenceConversion, self.saveSentenceSelection(&sentence) else {
            return
        }
        let start = sentence.clauses.prefix(sentence.focus).reduce(0) { $0 + $1.length }
        let remaining = self.convertTarget.count - start
        let length = min(max(1, sentence.clauses[sentence.focus].length + count), remaining)
        guard length != sentence.clauses[sentence.focus].length else {
            return
        }
        self.characterTypeConversion = nil
        self.clearTypingCorrection()
        sentence.residualCorrection = nil
        self.didExperienceSegmentEdition = true
        let left = (self.getCleanLeftSideContext(maxCount: ContextLength.conversion) ?? "") + sentence.clauses.prefix(sentence.focus).map(\.selected.text).joined()
        let right = self.getCleanRightSideContext(maxCount: ContextLength.conversion) ?? ""
        let input = self.sentenceInput(start: start, length: length)
        let suffix = self.sentenceInput(start: start + length, length: remaining - length)
        let choices = self.sentenceChoices(for: input, left: left, right: suffix.convertTarget + right)
        let first = choices.first ?? Self.literalCandidate(for: input)
        sentence.clauses = Array(sentence.clauses.prefix(sentence.focus))
        sentence.clauses.append(.init(length: length, selected: first, choices: choices.isEmpty ? [first] : choices, loaded: true))
        if !suffix.convertTarget.isEmpty {
            let tail = self.sentenceChoices(for: suffix, left: left + first.text, right: right)
            let candidate = tail.first ?? Self.literalCandidate(for: suffix)
            sentence.clauses += Self.splitSentenceCandidate(candidate, reading: suffix.convertTarget)
        }
        self.resetAdditionalCandidates()
        self.sentenceConversion = sentence
        self.selectionIndex = 0
    }

    public func cancelSentenceConversion() {
        self.characterTypeConversion = nil
        if self.sentenceConversion != nil {
            self.sentenceConversion = nil
            self.didExperienceSegmentEdition = false
        }
    }

    @MainActor
    public func commitSentenceSelection(replacing candidate: Candidate? = nil) -> String? {
        guard var sentence = self.sentenceConversion else {
            return nil
        }
        let current = self.currentSentenceCandidate(in: sentence)
        let selected = candidate ?? current
        let result: Candidate
        if self.wholeSentenceCorrection(current, in: sentence) || self.wholeSentenceCorrection(selected, in: sentence) || sentence.clauses.count == 1 {
            result = selected
        } else {
            sentence.clauses[sentence.focus].selected = selected
            let pieces = sentence.clauses.map(\.selected)
            result = Candidate(
                text: pieces.map(\.text).joined(), value: pieces.reduce(0) { $0 + $1.value },
                composingCount: .inputCount(self.composingText.input.count), lastMid: pieces.last?.lastMid ?? 0,
                data: pieces.flatMap(\.data), isLearningTarget: pieces.allSatisfy { $0.isLearningTarget && !$0.data.isEmpty }
            )
        }
        if result.isLearningTarget && !result.data.isEmpty {
            self.withConverter { $0.setCompletedData(result) }
            self.withConverter { $0.updateLearningData(result) }
        }
        self.stopComposition()
        return result.text
    }

    /// - note: 画面更新との整合性を保つため、この関数の実行前に左文脈を取得し、これを引数として与える
    @MainActor public func prefixCandidateCommited(_ candidate: Candidate, leftSideContext: String) {
        self.cancelSentenceConversion()
        self.heldCompositionText = nil
        self.clearTypingCorrection()
        self.withConverter { $0.setCompletedData(candidate) }
        self.withConverter { $0.updateLearningData(candidate) }
        self.composingText.prefixComplete(composingCount: candidate.composingCount)

        if !self.composingText.isEmpty {
            // カーソルを右端に移動する
            _ = self.composingText.moveCursorFromCursorPosition(count: self.composingText.convertTarget.count - self.composingText.convertTargetCursorPosition)
            self.didExperienceSegmentEdition = false
            self.shouldShowCandidateWindow = true
            self.selectionIndex = nil
            self.updateRawCandidate(requestRichCandidates: true, forcedLeftSideContext: leftSideContext + candidate.text)
        }
    }

    public enum CandidateWindow: Sendable {
        case hidden
        case composing([Candidate], selectionIndex: Int?)
        case selecting([Candidate], selectionIndex: Int?)
    }

    public func requestSetCandidateWindowState(visible: Bool) {
        self.shouldShowCandidateWindow = visible
    }

    public func requestDebugWindowMode(enabled: Bool) {
        self.shouldShowDebugCandidateWindow = enabled
    }

    @MainActor
    public func requestSelectingNextCandidate() {
        if self.resumeCandidateSelectionAfterCharacterType() {
            return
        }
        self.isFixingAdditionalCandidateTop = false
        self.selectionIndex = (self.selectionIndex ?? -1) + 1
    }

    @MainActor
    public func requestSelectingPrevCandidate() {
        if self.resumeCandidateSelectionAfterCharacterType() {
            return
        }
        let selectionIndex = self.selectionIndex ?? 0

        if self.isFixingAdditionalCandidateTop && self.isShowingAdditionalCandidates {
            if self.candidateOffsetByAdditionalCandidates < self.additionalCandidates.count {
                self.showingAdditionalCandidateCount += 1
            }
            self.selectionIndex = 0
            return
        }

        if selectionIndex == 0, !self.isShowingAdditionalCandidates {
            self.showAdditionalCandidatesIfNeeded()
            let additionalCount = self.candidateOffsetByAdditionalCandidates
            if additionalCount > 0 {
                self.isFixingAdditionalCandidateTop = true
                self.selectionIndex = 0
                return
            }
        }
        if selectionIndex == 0, self.isShowingAdditionalCandidates, self.candidateOffsetByAdditionalCandidates < self.additionalCandidates.count {
            self.isFixingAdditionalCandidateTop = true
            self.showingAdditionalCandidateCount += 1
            self.selectionIndex = 0
            return
        }
        self.selectionIndex = max(0, selectionIndex - 1)
    }

    @MainActor
    public func requestSelectingAdditionalCandidates() {
        if self.resumeCandidateSelectionAfterCharacterType() {
            return
        }
        self.showAdditionalCandidatesIfNeeded()
        guard self.isShowingAdditionalCandidates else {
            return
        }
        self.showingAdditionalCandidateCount = self.additionalCandidates.count
        self.isFixingAdditionalCandidateTop = true
        self.selectionIndex = 0
    }

    public func requestSelectingRow(_ index: Int) {
        self.characterTypeConversion = nil
        if self.isFixingAdditionalCandidateTop, index != 0 {
            self.isFixingAdditionalCandidateTop = false
        }
        self.selectionIndex = max(0, index)
    }

    public func requestSelectingSuggestionRow(_ row: Int) {
        suggestSelectionIndex = row
    }

    public func stopSuggestionSelection() {
        self.selectionIndex = nil
    }

    public func requestResettingSelection() {
        self.selectionIndex = nil
        self.isFixingAdditionalCandidateTop = false
        self.resetAdditionalCandidates()
    }

    public var selectedCandidate: Candidate? {
        if let conversion = self.characterTypeConversion {
            return conversion.candidate
        }
        if let selectionIndex, let candidates, candidates.indices.contains(selectionIndex) {
            return candidates[selectionIndex]
        }
        return nil
    }

    public func getCurrentCandidateWindow(inputState: InputState) -> CandidateWindow {
        if self.hasCharacterTypeConversion {
            return .hidden
        }
        switch inputState {
        case .none, .replaceSuggestion, .attachDiacritic, .unicodeInput:
            return .hidden
        case .composing, .previewing:
            if inputState == .composing, self.heldCompositionText != nil {
                return .hidden
            }
            if self.typingCorrectionTarget == self.convertTarget, Config.DebugTypoCorrection().value,
               !self.typingCorrectionCandidates.isEmpty, let candidates = self.candidates, !candidates.isEmpty {
                return .composing(Array(candidates.prefix(4)), selectionIndex: 0)
            }
            if inputState == .composing, !self.liveConversionEnabled, let firstCandidate = self.rawCandidates?.mainResults.first {
                return .composing([firstCandidate], selectionIndex: 0)
            } else {
                return .hidden
            }
        case .selecting:
            if self.shouldShowDebugCandidateWindow {
                self.selectionIndex = max(0, min(self.selectionIndex ?? 0, debugCandidates.count - 1))
                return .selecting(debugCandidates, selectionIndex: self.selectionIndex)
            } else if self.shouldShowCandidateWindow, let candidates, !candidates.isEmpty {
                self.selectionIndex = max(0, min(self.selectionIndex ?? 0, candidates.count - 1))
                return .selecting(candidates, selectionIndex: self.selectionIndex)
            } else {
                return .hidden
            }
        }
    }

    public struct MarkedText: Sendable, Equatable, Hashable, Sequence {
        public enum FocusState: Sendable, Equatable, Hashable {
            case focused
            case unfocused
            case none
        }

        public struct Element: Sendable, Equatable, Hashable {
            public var content: String
            public var focus: FocusState
        }
        var text: [Element]

        public var selectionRange: NSRange

        public init(text: [Element], selectionRange: NSRange) {
            self.text = text
            self.selectionRange = selectionRange
        }

        public func makeIterator() -> Array<Element>.Iterator {
            text.makeIterator()
        }

        var isEmpty: Bool {
            self.text.isEmpty
        }
    }

    @MainActor
    // swiftlint:disable:next cyclomatic_complexity
    public func previewCharacterType(_ function: UserAction.Function, inputState: InputState) {
        guard !self.composingText.isEmpty else {
            return
        }
        let target: ComposingText
        if inputState == .selecting, let sentence = self.sentenceConversion {
            let start = sentence.clauses.prefix(sentence.focus).reduce(0) { $0 + $1.length }
            target = self.sentenceInput(start: start, length: sentence.clauses[sentence.focus].length)
        } else {
            // プレビュー中は全文を対象とする。古い文節選択は引き継がない。
            if self.sentenceConversion != nil {
                self.cancelSentenceConversion()
            }
            target = self.composingText
        }

        let cycle = if let previous = self.characterTypeConversion, previous.function == function {
            (previous.cycle + 1) % 3
        } else {
            0
        }
        // 末尾の n などを読みへ確定する処理も、元のキー列には触れずコピー上で行う。
        var finalized = target
        if finalized.input.last?.piece != .compositionSeparator {
            finalized.insertAtCursorPosition([.init(piece: .compositionSeparator, inputStyle: self.lastInputStyle)])
        }
        let reading = finalized.convertTarget
        let raw = target.input.map(\.piece).inputString(preferIntention: false)
        let text: String
        switch function {
        case .six:
            text = reading.toHiragana()
        case .seven:
            text = reading.toKatakana()
        case .eight:
            let kana = reading.toKatakana()
            text = kana.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? kana
        case .nine, .ten:
            let roman = switch cycle {
            case 1: raw.uppercased()
            case 2: raw.prefix(1).uppercased() + raw.dropFirst().lowercased()
            default: raw.lowercased()
            }
            text = roman.applyingTransform(.fullwidthToHalfwidth, reverse: function == .nine) ?? roman
        }
        let candidate = Candidate(
            text: text, value: 0, composingCount: .inputCount(target.input.count),
            lastMid: 0, data: [], isLearningTarget: false
        )
        self.clearTypingCorrection()
        self.resetAdditionalCandidates()
        self.characterTypeConversion = .init(function: function, cycle: cycle, candidate: candidate)
    }

    private func resumeCandidateSelectionAfterCharacterType() -> Bool {
        guard self.hasCharacterTypeConversion else {
            return false
        }
        self.characterTypeConversion = nil
        self.shouldShowCandidateWindow = true
        self.selectionIndex = 0
        return true
    }

    @MainActor
    public func getModifiedRubyCandidate(inputState: InputState, _ transform: (String) -> String) -> Candidate {
        let (ruby, composingCount): (String, ComposingCount) = switch inputState {
        case .selecting:
            if let selectedRuby = selectedCandidate?.data.map({ $0.ruby }).joined(), !selectedRuby.isEmpty {
                // `selectedCandidate.data` の全ての `ruby` を連結して返す
                (selectedRuby, .surfaceCount(selectedRuby.count))
            } else if let input = self.focusedSentenceInput() {
                (input.convertTarget, .inputCount(input.input.count))
            } else {
                // 選択範囲なしの場合はconvertTargetを返す
                (self.convertTarget, .inputCount(self.composingText.input.count))
            }
        case .composing, .previewing, .none, .replaceSuggestion, .attachDiacritic, .unicodeInput:
            (self.convertTarget, .inputCount(self.composingText.input.count))
        }
        let candidateText = transform(ruby)
        return Candidate(
            text: candidateText,
            value: 0,
            composingCount: composingCount,
            lastMid: 0,
            data: [DicdataElement(
                word: candidateText,
                ruby: ruby,
                cid: CIDData.固有名詞.cid,
                mid: MIDData.一般.mid,
                value: 0
            )]
        )
    }

    @MainActor
    public func getModifiedRomanCandidate(inputState: InputState = .composing, _ transform: (String) -> String) -> Candidate {
        let targetComposingText: ComposingText
        switch inputState {
        case .selecting:
            targetComposingText = self.focusedSentenceInput() ?? self.composingText.prefixToCursorPosition()
        case .composing, .previewing, .none, .replaceSuggestion, .attachDiacritic, .unicodeInput:
            targetComposingText = self.composingText
        }
        let inputString = targetComposingText.input.map(\.piece).inputString(preferIntention: false)
        let composingCount: ComposingCount = .inputCount(targetComposingText.input.count)
        let candidateText = transform(inputString)
        let candidate = Candidate(
            text: candidateText,
            value: 0,
            composingCount: composingCount,
            lastMid: 0,
            data: [DicdataElement(
                word: candidateText,
                ruby: inputString,
                cid: CIDData.固有名詞.cid,
                mid: MIDData.一般.mid,
                value: 0
            )]
        )
        return candidate
    }

    @MainActor
    private func createAdditionalCandidates() -> [CandidatePresentation] {
        let candidates: [(candidate: Candidate, annotationText: String?)] = [
            (self.getModifiedRomanCandidate(inputState: .selecting) { $0 }, "英数"),
            (self.getModifiedRomanCandidate(inputState: .selecting) { $0.applyingTransform(.fullwidthToHalfwidth, reverse: true) ?? $0 }, "全角英数"),
            (self.getModifiedRubyCandidate(inputState: .selecting) { $0.toKatakana().applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? $0 }, "半角カナ"),
            (self.getModifiedRubyCandidate(inputState: .selecting) { $0.toKatakana() }, "カタカナ"),
            (self.getModifiedRubyCandidate(inputState: .selecting) { $0.toHiragana() }, "ひらがな")
        ]
        return candidates.map {
            .init(
                candidate: $0.candidate,
                displayContext: .init(annotationText: $0.annotationText)
            )
        }
    }

    @MainActor
    private func showAdditionalCandidatesIfNeeded() {
        if self.isShowingAdditionalCandidates {
            return
        }
        guard !self.convertTarget.isEmpty else {
            self.resetAdditionalCandidates()
            return
        }
        let candidates = self.createAdditionalCandidates()
        guard !candidates.isEmpty else {
            self.resetAdditionalCandidates()
            return
        }
        self.additionalCandidates = candidates
        self.isShowingAdditionalCandidates = true
        self.showingAdditionalCandidateCount = 1
    }

    private func resetAdditionalCandidates() {
        self.isShowingAdditionalCandidates = false
        self.additionalCandidates = []
        self.showingAdditionalCandidateCount = 0
        self.isFixingAdditionalCandidateTop = false
    }

    /// 英数字の直後の通常のピリオドキーは半角ピリオドとして入力する。
    /// 入力表の特殊なキー列と、Optionなどの明示的な句読点操作は変更しない。
    @MainActor
    public func resolveContextualPeriod(
        _ action: UserAction, eventCore: KeyEventCore, inputState: InputState,
        inputStyle: @autoclosure () -> InputStyle,
        precedingCommittedCharacter: @autoclosure () -> Character?
    ) -> UserAction {
        guard eventCore.modifierFlags.isEmpty, eventCore.characters == ".",
              case .input(let pieces) = action,
              pieces.count == 1, ["。", "．"].contains(pieces.inputString()) else {
            return action
        }
        let preceding: Character?
        switch inputState {
        case .none where self.isEmpty, .composing where self.isEmpty:
            preceding = precedingCommittedCharacter()
        case .composing:
            preceding = self.periodPrecedingCompositionCharacter(pieces: pieces, inputStyle: inputStyle)
        case .selecting, .previewing:
            preceding = self.getCurrentMarkedText(inputState: inputState).map(\.content).joined().last
        default:
            return action
        }
        return Self.isPeriodAlphanumeric(preceding) ? .input([.character(".")]) : action
    }

    private func periodPrecedingCompositionCharacter(pieces: [InputPiece], inputStyle: () -> InputStyle) -> Character? {
        guard self.composingText.isAtEndIndex else {
            return nil
        }
        if let conversion = self.characterTypeConversion {
            return conversion.candidate.text.last
        }
        if let held = self.heldCompositionText {
            return held.last
        }
        // 「nihon」の末尾の n は未確定の「ん」。英字として誤判定しない。
        guard Self.isPeriodAlphanumeric(self.convertTarget.last) else {
            return nil
        }
        let style = inputStyle()
        guard let punctuation = Self.continuationPunctuation(pieces: pieces, inputStyle: style) else {
            return nil
        }
        var finalized = self.composingText
        finalized.insertAtCursorPosition([.init(piece: .compositionSeparator, inputStyle: style)])
        guard Self.isPeriodAlphanumeric(finalized.convertTarget.last) else {
            return nil
        }
        var probe = self.composingText
        probe.insertAtCursorPosition(pieces.map { .init(piece: $0, inputStyle: style) })
        guard probe.convertTarget == finalized.convertTarget + punctuation else {
            return nil
        }
        // 半角ピリオドでも入力表の別の記号に変化しないことを確認する。
        var literal = self.composingText
        literal.insertAtCursorPosition([.init(piece: .character("."), inputStyle: style)])
        return literal.convertTarget == finalized.convertTarget + "." ? finalized.convertTarget.last : nil
    }

    private static func isPeriodAlphanumeric(_ character: Character?) -> Bool {
        guard let character, character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else {
            return false
        }
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return true
        default:
            return false
        }
    }

    /// 次の入力を開始する前に、選択済みの表記を確定する。
    /// 句読点では未変換の文も確定するが、入力表の特殊なキー列は従来通り扱う。
    @MainActor
    public func commitBeforeContinuingInput(
        inputState: InputState, pieces: [InputPiece], inputStyle: InputStyle, commit: (String) -> Void
    ) -> (text: String, consumedInput: Bool)? {
        guard !self.isEmpty, !pieces.isEmpty else {
            return nil
        }
        let punctuation = Self.continuationPunctuation(pieces: pieces, inputStyle: inputStyle)
        if inputState == .selecting || inputState == .previewing || (inputState == .composing && (self.heldCompositionText != nil || self.hasCharacterTypeConversion)) {
            let text = self.commitMarkedText(inputState: inputState)
            return self.holdContinuationPunctuation(punctuation, after: text, commit: commit)
        }
        guard inputState == .composing, let punctuation, self.composingText.isAtEndIndex else {
            return nil
        }
        // 例: z, のように入力表で別の記号になるキー列は自動確定しない。
        var probe = self.composingText
        probe.insertAtCursorPosition(pieces.map { .init(piece: $0, inputStyle: inputStyle) })
        var finalized = self.composingText
        finalized.insertAtCursorPosition([.init(piece: .compositionSeparator, inputStyle: inputStyle)])
        guard probe.convertTarget == finalized.convertTarget + punctuation else {
            return nil
        }
        self.beginCandidateSelection(inputStyle: inputStyle)
        let text = self.commitMarkedText(inputState: .selecting)
        return self.holdContinuationPunctuation(punctuation, after: text, commit: commit)
    }

    /// 文の本体だけを確定し、句読点はEnterまたは次の入力まで保持する。
    @MainActor
    private func holdContinuationPunctuation(_ punctuation: String?, after text: String, commit: (String) -> Void) -> (text: String, consumedInput: Bool) {
        // insertText が同期的に commitComposition を呼び戻すことがある。
        // 旧 composition が空の間にクライアントへの確定を完了させる。
        commit(text)
        guard let punctuation else {
            return (text, false)
        }
        self.insertAtCursorPosition(punctuation, inputStyle: .direct, skipUpdate: true)
        self.heldCompositionText = punctuation
        return (text, true)
    }

    private static func continuationPunctuation(pieces: [InputPiece], inputStyle: InputStyle) -> String? {
        let intended = pieces.inputString(preferIntention: true)
        guard pieces.count == 1, ["、", "。", "，", "．"].contains(intended) else {
            return nil
        }
        var probe = ComposingText()
        probe.insertAtCursorPosition(pieces.map { .init(piece: $0, inputStyle: inputStyle) })
        return probe.convertTarget == intended ? intended : nil
    }

    @MainActor
    public func commitMarkedText(inputState: InputState) -> String {
        if inputState == .selecting, let text = self.commitSentenceSelection() {
            return text
        }
        if let conversion = self.characterTypeConversion {
            let text = conversion.candidate.text
            self.stopComposition()
            return text
        }
        let markedText = self.getCurrentMarkedText(inputState: inputState)
        let text = markedText.reduce(into: "") {$0.append(contentsOf: $1.content)}
        if let candidate = self.candidates?.first(where: {$0.text == text}) {
            self.prefixCandidateCommited(candidate, leftSideContext: "")
        }
        self.stopComposition()
        return text
    }

    // サジェスト候補を設定するメソッド
    public func setReplaceSuggestions(_ candidates: [Candidate]) {
        self.replaceSuggestions = candidates
        self.suggestSelectionIndex = nil
    }

    // サジェスト候補の選択状態をリセット
    public func resetSuggestionSelection() {
        suggestSelectionIndex = nil
    }

    public func clearTypingCorrection() {
        self.typingCorrectionTarget = nil
        self.typingCorrectionCandidates = []
        self.typingCorrectionInsertionIndex = 1
    }

    public var canRequestTypingCorrection: Bool {
        guard self.heldCompositionText == nil, !self.hasCharacterTypeConversion,
              Config.DebugTypoCorrection().value, self.lastOperation == .insert,
              self.composingText.isAtEndIndex, !self.didExperienceSegmentEdition,
              (3 ... 32).contains(self.convertTarget.count) else {
            return false
        }
        let kanaCount = self.convertTarget.filter { TypingTypoEdits.isKanaReading(String($0)) }.count
        return kanaCount >= 2 && self.convertTarget.unicodeScalars.allSatisfy {
            (0x3041 ... 0x3096).contains($0.value) || (0x30A1 ... 0x30FA).contains($0.value) || $0.value == 0x30FC || (97 ... 122).contains($0.value)
        }
    }

    public var hasEvaluatedTypingCorrection: Bool {
        self.typingCorrectionTarget == self.convertTarget
    }

    @MainActor
    private func rawTypingCorrectionAlternatives() -> [String] {
        guard self.lastInputStyle == .mapped(id: .defaultRomanToKana) || self.lastInputStyle == .roman2kana else {
            return []
        }
        // 変換テーブルを自作せず、実際の入力キーを既存の変換テーブルに通す。
        let keys = self.composingText.input.map(\.piece).inputString()
        return TypingTypoEdits.rawReadings(keys, inputStyle: self.lastInputStyle)
    }

    @MainActor
    public func refreshTypingCorrection(leftSideContext: String) async -> Bool {
        guard self.canRequestTypingCorrection, !self.hasEvaluatedTypingCorrection,
              DebugTypoCorrectionWeights.canReadRequiredWeightFiles(modelDirectoryURL: self.downloadedInputN5LMDir) else {
            return false
        }
        let target = self.convertTarget
        let alternatives = self.rawTypingCorrectionAlternatives()
        let readings = await TypingTypoRanker.shared.rank(
            target: target, leftContext: leftSideContext, rawAlternatives: alternatives, modelDirectory: self.downloadedInputN5LMDir
        )
        guard !Task.isCancelled, self.canRequestTypingCorrection, self.convertTarget == target,
              !self.hasEvaluatedTypingCorrection else {
            return false
        }
        // 別の読みを通常変換のセッションに混ぜない。候補だけを取り出し、
        // 元の入力の全範囲に対応させる。学習データには誤打鍵を登録しない。
        let requestOptions = self.options(
            leftSideContext: leftSideContext, rightSideContext: nil, requestRichCandidates: false,
            requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled
        )
        let candidate = Self.selectTypingCorrectionCandidate(
            converter: self.kanaKanjiConverter, original: self.composingText,
            options: requestOptions, readings: readings
        )
        let candidates = candidate.map { [$0] } ?? []
        self.typingCorrectionTarget = target
        self.typingCorrectionCandidates = candidates
        // 選択中の候補より後ろに追加することで、遅れて届いた候補が選択をずらさない。
        self.typingCorrectionInsertionIndex = max(1, (self.selectionIndex ?? 0) - self.candidateOffsetByAdditionalCandidates + 1)
        return !candidates.isEmpty
    }

    /// 同じ辞書変換条件で原文と訂正案を比較する。Zenzaiの順位や予測補完のスコアは混ぜない。
    @MainActor
    static func selectTypingCorrectionCandidate(
        converter: KanaKanjiConverter, original: ComposingText,
        options: ConvertRequestOptions, readings: [String]
    ) -> Candidate? {
        guard !readings.isEmpty else {
            return nil
        }
        var dictionaryOptions = options
        dictionaryOptions.zenzaiMode = .off
        dictionaryOptions.requireJapanesePrediction = .disabled
        dictionaryOptions.requireEnglishPrediction = .disabled
        dictionaryOptions.typoCorrectionMode = .disabled
        dictionaryOptions.experimentalZenzaiPredictiveInput = false

        func dictionaryCandidate(for input: ComposingText) -> Candidate? {
            let session = converter.createSession()
            defer { converter.removeSession(session) }
            let reading = input.convertTarget.toKatakana()
            let result = try? converter.withSession(session) {
                converter.requestCandidates(input, options: dictionaryOptions)
            }
            return result?.mainResults.first {
                $0.inputable && !$0.data.isEmpty && $0.actions.isEmpty && $0.value.isFinite
                    && input.isWholeComposingText(composingCount: $0.composingCount)
                    && $0.data.map(\.ruby).joined().toKatakana() == reading
            }
        }

        let ordinary = dictionaryCandidate(for: original)
        for reading in readings {
            var correctedText = ComposingText()
            correctedText.insertAtCursorPosition(reading, inputStyle: .direct)
            guard var candidate = dictionaryCandidate(for: correctedText) else {
                continue
            }
            if let ordinary {
                guard candidate.text != ordinary.text,
                      TypingTypoEdits.dictionarySupportsCorrection(
                          originalValue: Double(ordinary.value), originalLength: original.convertTarget.count,
                          correctedValue: Double(candidate.value), correctedLength: correctedText.convertTarget.count
                      ) else {
                    continue
                }
            }
            candidate.composingCount = .inputCount(original.input.count)
            candidate.isLearningTarget = false
            return candidate
        }
        return nil
    }

    public func requestTypoCorrectionPredictionCandidates() -> [PredictionCandidate] {
        guard Config.DebugTypoCorrection().value else {
            return []
        }
        guard let backspaceAdjustedPredictionCandidate else {
            return []
        }
        return [backspaceAdjustedPredictionCandidate]
    }

    public static func preferredPredictionCandidates(
        typoCorrectionCandidates: [PredictionCandidate],
        predictionCandidates: [PredictionCandidate]
    ) -> [PredictionCandidate] {
        if !typoCorrectionCandidates.isEmpty {
            return typoCorrectionCandidates
        }
        return predictionCandidates
    }

    public static func shouldPresentTypoCorrectionPredictionCandidate(
        candidateDisplayText: String,
        previousComposingDisplayText: String
    ) -> Bool {
        // 削除前の previousComposingText と同じ表示候補は、訂正候補としては提示しない。
        candidateDisplayText != previousComposingDisplayText
    }

    public func requestPredictionCandidates() -> [PredictionCandidate] {
        guard let candidate = self.firstPredictionCandidate(),
              let prediction = Self.makePredictionCandidate(currentTarget: self.composingText.convertTarget, candidate: candidate) else {
            return []
        }
        return [prediction]
    }

    private func firstPredictionCandidate() -> Candidate? {
        guard Config.DebugPredictiveTyping().value else {
            return nil
        }

        let target = self.composingText.convertTarget
        guard !target.isEmpty else {
            return nil
        }

        guard let rawCandidates else {
            return nil
        }

        return rawCandidates.predictionResults.first {
            Self.makePredictionCandidate(currentTarget: target, candidate: $0) != nil
        }
    }

    static func makePredictionCandidate(
        currentTarget: String,
        candidate: Candidate
    ) -> PredictionCandidate? {
        var matchTarget = currentTarget
        var deleteCount = 0
        if let last = matchTarget.last,
           last.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.letters.contains($0) }) {
            matchTarget.removeLast()
            deleteCount = 1
        }
        guard matchTarget.count >= 2 else {
            return nil
        }

        let readingHiragana = candidate.data.map(\.ruby).joined().toHiragana()
        let matchTargetHiragana = matchTarget.toHiragana()
        guard readingHiragana.hasPrefix(matchTargetHiragana) else {
            return nil
        }
        guard matchTargetHiragana.count < readingHiragana.count else {
            return nil
        }

        let appendText = String(readingHiragana.dropFirst(matchTargetHiragana.count))
        guard !appendText.isEmpty else {
            return nil
        }

        return .init(displayText: candidate.text, appendText: appendText, deleteCount: deleteCount)
    }

    @MainActor
    public func acceptPredictionCandidate() {
        if let prediction = self.requestTypoCorrectionPredictionCandidates().first {
            self.acceptTypoCorrectionPredictionCandidate(prediction)
        } else if let candidate = self.firstPredictionCandidate() {
            self.acceptPredictionCandidate(candidate)
        }
    }

    @MainActor
    func acceptPredictionCandidate(_ candidate: Candidate) {
        guard self.withConverter({ $0.acceptPredictionCandidate(candidate, composingText: &self.composingText) }) else {
            return
        }
        self.clearTypingCorrection()
        self.lastInputStyle = .direct
        self.lastOperation = .insert
        self.shouldShowCandidateWindow = !self.liveConversionEnabled
        self.updateRawCandidate()
        self.requestResettingSelection()
        self.heldCompositionText = candidate.text
    }

    @MainActor
    func acceptTypoCorrectionPredictionCandidate(_ prediction: PredictionCandidate) {
        self.heldCompositionText = nil
        self.clearTypingCorrection()
        self.backspaceAdjustedPredictionCandidate = nil
        self.backspaceTypoCorrectionLock = nil
        if prediction.deleteCount > 0 {
            self.deleteBackwardFromCursorPosition(count: prediction.deleteCount, skipUpdate: true)
        }
        if !prediction.appendText.isEmpty {
            self.insertAtCursorPosition(prediction.appendText, inputStyle: .direct)
        } else {
            self.shouldShowCandidateWindow = !self.liveConversionEnabled
            self.updateRawCandidate()
        }
        self.requestResettingSelection()
        if !self.composingText.isEmpty {
            self.heldCompositionText = prediction.displayText
        }
    }

    @MainActor
    private func requestTypoCorrectionCandidates(composingText targetComposingText: ComposingText, inputStyle: InputStyle) -> [String] {
        guard !targetComposingText.isEmpty else {
            return []
        }

        let leftSideContext = self.getCleanLeftSideContext(maxCount: ContextLength.conversion) ?? ""
        let typoCandidates = self.withConverter { converter in
            converter.experimentalRequestTypoCorrection(
                leftSideContext: leftSideContext,
                composingText: targetComposingText,
                options: options(
                    leftSideContext: leftSideContext,
                    rightSideContext: nil,
                    requestRichCandidates: false,
                    requireJapanesePrediction: .disabled,
                    requireEnglishPrediction: .disabled
                ),
                inputStyle: inputStyle,
                config: .init(
                    languageModel: .ngram(.init(prefix: self.downloadedInputN5LMDir.path + "/lm_", n: 5, d: 0.75)),
                    beamSize: 16,
                    topK: 32,
                    nBest: 3
                )
            )
        }

        var seen: Set<String> = []
        return typoCandidates.compactMap { candidate in
            let text = candidate.convertedText.toHiragana()
            guard !text.isEmpty else {
                return nil
            }
            guard seen.insert(text).inserted else {
                return nil
            }
            return text
        }
    }

    @MainActor
    private func convertedText(reading: String, leftSideContext: String?) -> String? {
        var composingText = ComposingText()
        composingText.insertAtCursorPosition(reading, inputStyle: .direct)

        let result = self.withConverter { converter in
            converter.requestCandidates(
                composingText,
                options: options(
                    leftSideContext: leftSideContext,
                    rightSideContext: nil,
                    requestRichCandidates: false,
                    requireJapanesePrediction: .disabled,
                    requireEnglishPrediction: .disabled
                )
            )
        }
        return result.mainResults.first?.text
    }

    @MainActor
    private func lmBasedBackspaceTypoCorrectionLock(previousComposingText: ComposingText) -> BackspaceTypoCorrectionLock? {
        let typoCorrectionCandidates = self.requestTypoCorrectionCandidates(
            composingText: previousComposingText,
            inputStyle: self.lastInputStyle
        )
        guard let correctedReading = typoCorrectionCandidates.first else {
            return nil
        }

        let correctedDisplayText = self.convertedText(
            reading: correctedReading,
            leftSideContext: self.getCleanLeftSideContext(maxCount: ContextLength.conversion)
        ) ?? correctedReading
        let previousComposingDisplayText = self.convertedText(
            reading: previousComposingText.convertTarget,
            leftSideContext: self.getCleanLeftSideContext(maxCount: ContextLength.conversion)
        ) ?? previousComposingText.convertTarget
        guard Self.shouldPresentTypoCorrectionPredictionCandidate(
            candidateDisplayText: correctedDisplayText,
            previousComposingDisplayText: previousComposingDisplayText
        ) else {
            return nil
        }

        return .init(displayText: correctedDisplayText, targetReading: correctedReading)
    }

    static func makeBackspaceTypoCorrectionPredictionCandidate(
        currentConvertTarget: String,
        targetReading: String,
        displayText: String
    ) -> PredictionCandidate? {
        let operation = Self.makeSuffixEditOperation(from: currentConvertTarget, to: targetReading)
            ?? Self.makeSuffixEditOperation(from: currentConvertTarget.toHiragana(), to: targetReading)
        guard let operation else {
            return nil
        }
        return .init(displayText: displayText, appendText: operation.appendText, deleteCount: operation.deleteCount)
    }

    private static func makeSuffixEditOperation(from currentText: String, to targetText: String) -> (appendText: String, deleteCount: Int)? {
        let sharedPrefixLength = zip(currentText, targetText).prefix(while: ==).count
        let deleteCount = currentText.count - sharedPrefixLength
        let appendText = String(targetText.dropFirst(sharedPrefixLength))
        guard deleteCount > 0 || !appendText.isEmpty else {
            return nil
        }
        return (appendText, deleteCount)
    }

    // swiftlint:disable:next cyclomatic_complexity
    public func getCurrentMarkedText(inputState: InputState) -> MarkedText {
        switch inputState {
        case .none, .attachDiacritic:
            return MarkedText(text: [], selectionRange: .notFound)
        case .composing:
            if let conversion = self.characterTypeConversion {
                let text = conversion.candidate.text
                return MarkedText(text: [.init(content: text, focus: .unfocused)], selectionRange: NSRange(location: text.utf16.count, length: 0))
            }
            if let heldCompositionText = self.heldCompositionText,
               ["、", "。", "，", "．"].contains(heldCompositionText) {
                return MarkedText(text: [.init(content: heldCompositionText, focus: .unfocused)], selectionRange: NSRange(location: heldCompositionText.utf16.count, length: 0))
            }
            let text = if let heldCompositionText = self.heldCompositionText {
                heldCompositionText
            } else if self.lastOperation == .delete {
                // 削除のあとは常にひらがなを示す
                self.composingText.convertTarget
            } else if self.liveConversionEnabled,
                      self.composingText.convertTarget.count > 1,
                      let firstCandidate = self.rawCandidates?.mainResults.first {
                // それ以外の場合、ライブ変換が有効なら
                firstCandidate.text
            } else {
                // それ以外
                self.composingText.convertTarget
            }
            return MarkedText(text: [.init(content: text, focus: .none)], selectionRange: .notFound)
        case .previewing:
            if let sentence = self.sentenceConversion {
                let selected = self.currentSentenceCandidate(in: sentence)
                let text = self.wholeSentenceCorrection(selected, in: sentence) ? selected.text : sentence.clauses.enumerated().map {
                    $0.offset == sentence.focus ? selected.text : $0.element.selected.text
                }.joined()
                return MarkedText(text: [.init(content: text, focus: .none)], selectionRange: .notFound)
            }
            if let fullCandidate = self.rawCandidates?.mainResults.first,
               self.composingText.isWholeComposingText(composingCount: fullCandidate.composingCount) {
                return MarkedText(text: [.init(content: fullCandidate.text, focus: .none)], selectionRange: .notFound)
            } else {
                return MarkedText(text: [.init(content: self.composingText.convertTarget, focus: .none)], selectionRange: .notFound)
            }
        case .selecting:
            if let sentence = self.sentenceConversion {
                let selected = self.currentSentenceCandidate(in: sentence)
                if self.wholeSentenceCorrection(selected, in: sentence) {
                    return MarkedText(text: [.init(content: selected.text, focus: .focused)], selectionRange: NSRange(location: selected.text.utf16.count, length: 0))
                }
                let parts = sentence.clauses.enumerated().map { index, clause in
                    MarkedText.Element(content: index == sentence.focus ? selected.text : clause.selected.text, focus: index == sentence.focus ? .focused : .unfocused)
                }
                let end = parts.prefix(sentence.focus + 1).reduce(0) { $0 + $1.content.utf16.count }
                return MarkedText(text: parts, selectionRange: NSRange(location: end, length: 0))
            }
            if let conversion = self.characterTypeConversion {
                let text = conversion.candidate.text
                return MarkedText(text: [.init(content: text, focus: .focused)], selectionRange: NSRange(location: text.utf16.count, length: 0))
            }
            if let candidates, !candidates.isEmpty {
                self.selectionIndex = min(self.selectionIndex ?? 0, candidates.count - 1)
                var afterComposingText = self.composingText
                afterComposingText.prefixComplete(composingCount: candidates[self.selectionIndex!].composingCount)
                return MarkedText(
                    text: [
                        .init(content: candidates[self.selectionIndex!].text, focus: .focused),
                        .init(content: afterComposingText.convertTarget, focus: .unfocused)
                    ],
                    selectionRange: NSRange(location: candidates[self.selectionIndex!].text.count, length: 0)
                )
            } else {
                return MarkedText(text: [.init(content: self.composingText.convertTarget, focus: .none)], selectionRange: .notFound)
            }
        case .replaceSuggestion:
            // サジェスト候補の選択状態を独立して管理
            if let index = suggestSelectionIndex,
               replaceSuggestions.indices.contains(index) {
                return MarkedText(
                    text: [.init(content: replaceSuggestions[index].text, focus: .focused)],
                    selectionRange: NSRange(location: replaceSuggestions[index].text.count, length: 0)
                )
            } else {
                return MarkedText(
                    text: [.init(content: composingText.convertTarget, focus: .none)],
                    selectionRange: .notFound
                )
            }
        case .unicodeInput(let codePoint):
            // Unicode入力モード: "U+" + コードポイントを表示
            let displayText = "U+" + codePoint
            return MarkedText(
                text: [.init(content: displayText, focus: .none)],
                selectionRange: NSRange(location: displayText.count, length: 0)
            )
        }
    }
}

public protocol SegmentManagerDelegate: AnyObject {
    func getLeftSideContext(maxCount: Int) -> String?
    func getRightSideContext(maxCount: Int) -> String?
}

private extension ComposingText {
    func isWholeComposingText(composingCount: ComposingCount) -> Bool {
        var c = self
        c.prefixComplete(composingCount: composingCount)
        return c.isEmpty
    }
}

// 通常入力の訂正は、既存の入力用 N-gram の確率で小さな編集候補を比較する。
// 推論は共有 Converter のセッションや UI スレッドから分離する。
actor TypingTypoRanker {
    static let shared = TypingTypoRanker()

    private var modelDirectory: URL?
    private var model: EfficientNGram?
    private var tokenizer: ZenzTokenizer?

    func rank(target: String, leftContext: String, rawAlternatives: [String], modelDirectory: URL) -> [String] {
        guard !Task.isCancelled else {
            return []
        }
        if self.modelDirectory != modelDirectory || self.model == nil {
            let tokenizer = ZenzTokenizer()
            self.tokenizer = tokenizer
            self.model = EfficientNGram(baseFilename: modelDirectory.appendingPathComponent("lm").path, n: 5, d: 0.75, tokenizer: tokenizer)
            self.modelDirectory = modelDirectory
        }
        guard let model, let tokenizer else {
            return []
        }
        var evaluator = TypingTypoModelEvaluator(model: model, tokenizer: tokenizer, leftContext: leftContext)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        // 入力が変化した場合は、古い候補を計算し続けない。
        func shouldStop() -> Bool {
            Task.isCancelled || clock.now >= deadline
        }
        return evaluator.rank(target: target, rawAlternatives: rawAlternatives, shouldStop: shouldStop)
    }
}

private struct TypingTypoModelEvaluator {
    let model: EfficientNGram
    let tokenizer: ZenzTokenizer
    let context: [Int]
    let alphabet: [(Character, Int)]
    private var probabilities: [[Int]: [Double]] = [:]
    private var scores: [String: Double] = [:]

    init(model: EfficientNGram, tokenizer: ZenzTokenizer, leftContext: String) {
        self.model = model
        self.tokenizer = tokenizer
        // AZKKC の ZenzPromptBuilder.typoCorrectionPromptPrefix と同じ入力 LM 用の形式。
        let prompt = leftContext.isEmpty ? "\u{EE00}" : "\u{EE02}" + leftContext + "\u{EE00}"
        self.context = Array(tokenizer.encode(text: prompt).suffix(4))
        self.alphabet = (0x30A1 ... 0x30FA).compactMap { value in
            guard let scalar = UnicodeScalar(value) else {
                return nil
            }
            let character = Character(scalar)
            let ids = tokenizer.encode(text: String(character))
            guard ids.count == 1, let id = ids.first else {
                return nil
            }
            return (character, id)
        }
    }

    private mutating func distribution(_ history: [Int]) -> [Double] {
        let key = Array(history.suffix(4))
        if let cached = probabilities[key] {
            return cached
        }
        let values = model.bulkPredict(key).map { max($0, 1e-20) }
        let sum = values.reduce(0, +)
        let result = values.map { $0 / sum }
        // キャッシュは入力ごとに破棄し、探索量・メモリを制限する。
        if probabilities.count < 512 { probabilities[key] = result }
        return result
    }

    private mutating func score(_ text: String) -> Double {
        if let cached = scores[text] {
            return cached
        }
        let ids = tokenizer.encode(text: text)
        guard !ids.isEmpty else {
            return -.infinity
        }
        var history = context
        var total = 0.0
        for id in ids {
            let values = distribution(history)
            guard values.indices.contains(id), values[id].isFinite else {
                return -.infinity
            }
            total += log(max(values[id], 1e-12))
            history = Array((history + [id]).suffix(4))
        }
        // 脱字の訂正と余分な打鍵の訂正を同じ長さ基準で評価する。
        let value = total / Double(ids.count)
        scores[text] = value
        return value
    }

    private mutating func proposals(after prefix: String) -> [Character] {
        let history = context + tokenizer.encode(text: prefix)
        let values = distribution(history)
        return alphabet.filter { values.indices.contains($0.1) }.sorted { lhs, rhs in
            if values[lhs.1] == values[rhs.1] {
                return lhs.0 < rhs.0
            }
            return values[lhs.1] > values[rhs.1]
        }.prefix(5).map(\.0)
    }

    mutating func rank(target: String, rawAlternatives: [String], shouldStop: () -> Bool) -> [String] {
        let original = target.toKatakana()
        let baseline = score(original) * Double(original.count)
        guard baseline.isFinite, !shouldStop() else {
            return []
        }
        var evaluated = Evaluated()
        let rawEvidence = Set(rawAlternatives.map { $0.toKatakana() })
        // 既知の正解語は一切使用しない。読み上での挿入・削除・置換・転置と、
        // 実際のローマ字入力を変形した候補を同じ言語モデルで評価する。
        var first = TypingTypoEdits.variants(of: original) { prefix in
            self.proposals(after: prefix)
        }
        for alternative in rawAlternatives {
            let reading = alternative.toKatakana()
            first[reading] = min(first[reading] ?? 2.0, 2.0)
        }
        self.evaluate(first, reference: (reading: original, score: baseline), rawEvidence: rawEvidence, evaluated: &evaluated, shouldStop: shouldStop)
        // 1編集で十分な改善が得られないときだけ、有望な読みを最大2件再探索する。
        let seeds = evaluated.scores.sorted(by: Self.higherScore).prefix(2)
        if (seeds.first?.value ?? -.infinity) < 3.0 {
            for seed in seeds {
                if shouldStop() {
                    break
                }
                guard let seedCost = evaluated.costs[seed.key] else {
                    continue
                }
                let variants = TypingTypoEdits.variants(of: seed.key) { prefix in
                    self.proposals(after: prefix)
                }.mapValues { $0 + seedCost }
                self.evaluate(variants, reference: (reading: original, score: baseline), rawEvidence: rawEvidence, evaluated: &evaluated, shouldStop: shouldStop)
            }
        }
        if Task.isCancelled {
            return []
        }
        // 内部では辞書比較用に少数を残すが、通常候補へ追加するのは最大1件。
        return evaluated.scores.filter { item in
            TypingTypoEdits.acceptsReading(
                original: original, proposed: item.key, improvement: item.value,
                originalMean: baseline / Double(original.count), rawEvidence: rawEvidence.contains(item.key)
            )
        }.sorted(by: Self.higherScore).prefix(3).map { $0.key.toHiragana() }
    }

    private static func higherScore(_ lhs: (key: String, value: Double), _ rhs: (key: String, value: Double)) -> Bool {
        if lhs.value == rhs.value {
            return lhs.key < rhs.key
        }
        return lhs.value > rhs.value
    }

    private struct Evaluated {
        var scores: [String: Double] = [:]
        var costs: [String: Double] = [:]
    }

    private mutating func evaluate(
        _ variants: [String: Double], reference: (reading: String, score: Double),
        rawEvidence: Set<String>, evaluated: inout Evaluated, shouldStop: () -> Bool
    ) {
        let (original, baseline) = reference
        let ordered = variants.sorted { lhs, rhs in
            if lhs.value == rhs.value {
                return lhs.key < rhs.key
            }
            return lhs.value < rhs.value
        }
        for (reading, cost) in ordered {
            if shouldStop() {
                break
            }
            guard TypingTypoEdits.isPlausibleReading(original: original, proposed: reading, rawEvidence: rawEvidence.contains(reading)) else {
                continue
            }
            if let existing = evaluated.costs[reading], existing <= cost {
                continue
            }
            evaluated.scores[reading] = score(reading) * Double(original.count) - cost - baseline
            evaluated.costs[reading] = cost
        }
    }
}

// 純粋な編集候補生成。単語やテストケースに依存する規則は持たない。
enum TypingTypoEdits {
    static func isKanaReading(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy {
            (0x3041 ... 0x3096).contains($0.value) || (0x30A1 ... 0x30FA).contains($0.value) || $0.value == 0x30FC
        }
    }

    /// 先頭・末尾への単なる補完を訂正として扱わない。複数編集にはより強い根拠が必要。
    static func isPlausibleReading(original: String, proposed: String, rawEvidence: Bool) -> Bool {
        guard proposed != original, isKanaReading(proposed), abs(proposed.count - original.count) <= 2 else {
            return false
        }
        if proposed.count > original.count && (proposed.hasPrefix(original) || proposed.hasSuffix(original)) {
            return false
        }
        return rawEvidence || editDistance(original, proposed) <= 2
    }

    static func acceptsReading(original: String, proposed: String, improvement: Double, originalMean: Double, rawEvidence: Bool) -> Bool {
        guard isPlausibleReading(original: original, proposed: proposed, rawEvidence: rawEvidence),
              improvement.isFinite, originalMean.isFinite else {
            return false
        }
        let distance = editDistance(original, proposed)
        // 実際の打鍵の近さを優先する。元の読みが自然なら、さらに高い改善幅を要求する。
        let minimum = rawEvidence || distance == 1 ? 2.5 : 4.5
        let confidencePenalty = originalMean >= -3.0 ? 2.0 : 0.0
        // 短い語の1文字変更でもローマ字では複数打鍵の変更になり得る。
        // 実打鍵の裏付けがない短い入力は、より慎重に扱う。
        let shortInputPenalty = original.count <= 4 && !rawEvidence ? 2.5 : 0.0
        return improvement >= minimum + confidencePenalty + shortInputPenalty
    }

    static func dictionarySupportsCorrection(originalValue: Double, originalLength: Int, correctedValue: Double, correctedLength: Int) -> Bool {
        guard originalLength > 0, correctedLength > 0, originalValue.isFinite, correctedValue.isFinite else {
            return false
        }
        // 長さの差を補正した同一辞書エンジンの評価値で、改善がない案を除く。
        return correctedValue / Double(correctedLength) >= originalValue / Double(originalLength) + 0.25
    }

    /// 隣接文字の転置を1編集とする距離。入力長は呼び出し側で制限済み。
    static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(lhs)
        let right = Array(rhs)
        var previousPrevious = Array(0 ... right.count)
        var previous = previousPrevious
        for i in left.indices {
            var current = [i + 1] + Array(repeating: 0, count: right.count)
            for j in right.indices {
                let substitution = previous[j] + (left[i] == right[j] ? 0 : 1)
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, substitution)
                if i > 0, j > 0, left[i] == right[j - 1], left[i - 1] == right[j] {
                    current[j + 1] = min(current[j + 1], previousPrevious[j - 1] + 1)
                }
            }
            previousPrevious = previous
            previous = current
        }
        return previous[right.count]
    }

    static func variants(of text: String, next: (String) -> [Character]) -> [String: Double] {
        let chars = Array(text)
        var result: [String: Double] = [:]
        func add(_ candidate: [Character], cost: Double) {
            let reading = String(candidate)
            if reading != text, !reading.isEmpty { result[reading] = min(result[reading] ?? cost, cost) }
        }
        for index in 0 ... chars.count {
            let prefix = Array(chars.prefix(index))
            let suffix = Array(chars.dropFirst(index))
            if index < chars.count {
                add(prefix + suffix.dropFirst(), cost: 2.5)
            }
            if index + 1 < chars.count {
                add(prefix + [chars[index + 1], chars[index]] + chars.dropFirst(index + 2), cost: 1.5)
            }
            for (rank, character) in next(String(prefix)).enumerated() {
                let cost = 2.0 + Double(rank) * 0.1
                add(prefix + [character] + suffix, cost: cost)
                if index < chars.count {
                    add(prefix + [character] + suffix.dropFirst(), cost: cost)
                }
            }
        }
        return result
    }

    @MainActor
    static func rawReadings(_ keys: String, inputStyle: InputStyle) -> [String] {
        let readings = self.rawVariants(keys).map { alternative in
            var text = ComposingText()
            text.insertAtCursorPosition(alternative, inputStyle: inputStyle)
            return text.convertTarget
        }
        return Set(readings.filter { self.isKanaReading($0) }).sorted()
    }

    static func rawVariants(_ keys: String) -> [String] {
        let chars = Array(keys)
        guard (3 ... 32).contains(chars.count), keys.unicodeScalars.allSatisfy({ (97 ... 122).contains($0.value) }) else {
            return []
        }
        var result: Set<String> = []
        for index in chars.indices {
            let prefix = Array(chars.prefix(index))
            let suffix = Array(chars.dropFirst(index))
            result.insert(String(prefix + suffix.dropFirst()))
            // 同じキーの連続打鍵が1回欠落した場合も検討する。
            result.insert(String(prefix + [chars[index]] + suffix))
            if index + 1 < chars.count {
                result.insert(String(prefix + [chars[index + 1], chars[index]] + chars.dropFirst(index + 2)))
            }
        }
        result.remove(keys)
        return result.sorted()
    }
}

// 標準ローマ字表で日本語の途中に残った子音1文字に限定する。
// 変換時だけ最大6案（削除1・母音補完5）を評価する。複数英字やカスタム入力表は触らない。
enum ResidualRomanEdits {
    struct Proposal {
        let residue: Character
        let readings: [String]
        let allowsAutomatic: Bool
    }

    struct Choice {
        let candidate: Candidate
        let automatic: Bool
    }

    @MainActor
    static func proposal(_ input: ComposingText) -> Proposal? {
        let reading = Array(input.convertTarget)
        guard (5 ... 160).contains(reading.count), input.isAtEndIndex,
              let style = input.input.first?.inputStyle,
              style == .roman2kana || style == .mapped(id: .defaultRomanToKana),
              input.input.allSatisfy({ $0.inputStyle == style }) else {
            return nil
        }
        let nonKana = reading.indices.filter { !TypingTypoEdits.isKanaReading(String(reading[$0])) }
        guard nonKana.count == 1, let index = nonKana.first,
              index >= 2, index < reading.count - 2 else {
            return nil
        }
        let residue = reading[index]
        // n は未完了の「ん」、x/y/z は変数や特殊キー列と衝突しやすいため対象外。
        guard "bcdfghjklmpqrstvw".contains(residue),
              input.input.map(\.piece).inputString().contains(residue) else {
            return nil
        }
        let prefix = String(reading.prefix(index))
        let suffix = String(reading.dropFirst(index + 1))
        var proposals = [prefix + suffix]
        for vowel in "aiueo" {
            var syllable = ComposingText()
            syllable.insertAtCursorPosition(String(residue) + String(vowel), inputStyle: style)
            if TypingTypoEdits.isKanaReading(syllable.convertTarget), syllable.convertTarget.count == 1 {
                let candidate = prefix + syllable.convertTarget + suffix
                if !proposals.contains(candidate) {
                    proposals.append(candidate)
                }
            }
        }
        // 直後が助詞になりうる場合は識別子との区別が難しい。候補提示に留める。
        let automatic = residue != "w" && !"はがをにとへでもやの".contains(reading[index + 1])
            && !["から", "まで", "より", "だけ", "など"].contains(where: { suffix.hasPrefix($0) })
        return .init(residue: residue, readings: proposals, allowsAutomatic: automatic)
    }

    static func choose(original: Candidate?, originalLength: Int, alternatives: [Candidate], allowsAutomatic: Bool) -> Choice? {
        guard originalLength > 0 else {
            return nil
        }
        let baseline = original.map { Double($0.value) / Double(originalLength) }
        let ranked = alternatives.compactMap { candidate -> (candidate: Candidate, gain: Double)? in
            guard candidate.value.isFinite, candidate.rubyCount > 0, candidate.text != original?.text else {
                return nil
            }
            let gain = if let baseline {
                Double(candidate.value) - baseline * Double(candidate.rubyCount)
            } else {
                Double(candidate.value) / Double(candidate.rubyCount)
            }
            guard gain.isFinite else {
                return nil
            }
            return (candidate, gain)
        }.sorted { lhs, rhs in
            if lhs.gain == rhs.gain {
                return lhs.candidate.rubyCount < rhs.candidate.rubyCount
            }
            return lhs.gain > rhs.gain
        }
        guard let best = ranked.first, baseline == nil || best.gain >= 2.5 else {
            return nil
        }
        let margin = best.gain - (ranked.dropFirst().first?.gain ?? -.infinity)
        let automatic = allowsAutomatic && baseline != nil && best.gain >= 6 && margin >= 1.5
        return .init(candidate: best.candidate, automatic: automatic)
    }
}
