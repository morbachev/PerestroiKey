import Core
import Foundation
import KanaKanjiConverterModule
import Testing

private let spaceEvent = KeyEventCore(
    modifierFlags: [],
    characters: " ",
    charactersIgnoringModifiers: " ",
    keyCode: 49
)

@Suite("InputState space key behavior in composing state")
struct InputStateSpaceTests {
    @Test func spaceInEnglishComposingAppendsSpace() {
        let (action, _) = InputState.composing.event(
            eventCore: spaceEvent,
            userAction: .space(prefersFullWidthWhenInput: false),
            inputLanguage: .english,
            liveConversionEnabled: false,
            enableDebugWindow: false,
            enableSuggestion: false
        )
        guard case .appendToMarkedText(let text) = action else {
            Issue.record("Expected appendToMarkedText, got \(action)")
            return
        }
        #expect(text == " ")
    }

    @Test func spaceInEnglishComposingAppendsSpaceEvenWithLiveConversion() {
        let (action, _) = InputState.composing.event(
            eventCore: spaceEvent,
            userAction: .space(prefersFullWidthWhenInput: false),
            inputLanguage: .english,
            liveConversionEnabled: true,
            enableDebugWindow: false,
            enableSuggestion: false
        )
        guard case .appendToMarkedText(let text) = action else {
            Issue.record("Expected appendToMarkedText, got \(action)")
            return
        }
        #expect(text == " ")
    }

    @Test(arguments: [true, false]) func japaneseSpaceSelectsImmediatelyAndAdvances(liveConversion: Bool) {
        let (action, callback) = InputState.composing.event(
            eventCore: spaceEvent,
            userAction: .space(prefersFullWidthWhenInput: false),
            inputLanguage: .japanese,
            liveConversionEnabled: liveConversion,
            enableDebugWindow: false,
            enableSuggestion: false
        )
        guard case .enterCandidateSelectionMode = action, case .transition(.selecting) = callback else {
            Issue.record("First Space must open the candidate list: \(action), \(callback)")
            return
        }
        let (next, nextCallback) = InputState.selecting.event(
            eventCore: spaceEvent, userAction: .space(prefersFullWidthWhenInput: false), inputLanguage: .japanese,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false
        )
        guard case .selectNextCandidate = next, case .fallthrough = nextCallback else {
            Issue.record("Second Space must advance: \(next), \(nextCallback)")
            return
        }
        let enterEvent = KeyEventCore(modifierFlags: [], characters: "\r", charactersIgnoringModifiers: "\r", keyCode: 36)
        let (enter, enterCallback) = InputState.selecting.event(
            eventCore: enterEvent, userAction: .enter, inputLanguage: .japanese,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false
        )
        guard case .commitMarkedText = enter, case .transition(.none) = enterCallback else {
            Issue.record("Enter must commit the entire marked sentence: \(enter), \(enterCallback)")
            return
        }
        let escapeEvent = KeyEventCore(modifierFlags: [], characters: nil, charactersIgnoringModifiers: nil, keyCode: 53)
        let (escape, escapeCallback) = InputState.selecting.event(
            eventCore: escapeEvent, userAction: .escape, inputLanguage: .japanese,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false
        )
        guard case .hideCandidateWindow = escape, case .transition(.composing) = escapeCallback else {
            Issue.record("Escape must return to composition: \(escape), \(escapeCallback)")
            return
        }
    }

    @Test(arguments: [true, false]) func arrowsMoveBetweenUncommittedClauses(liveConversion: Bool) {
        let arrowEvent = KeyEventCore(modifierFlags: [], characters: nil, charactersIgnoringModifiers: nil, keyCode: 124)
        let (right, rightCallback) = InputState.selecting.event(
            eventCore: arrowEvent, userAction: .navigation(.right), inputLanguage: .japanese,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false
        )
        guard case .moveSentenceFocus(1) = right, case .fallthrough = rightCallback else {
            Issue.record("Right must move without committing: \(right), \(rightCallback)")
            return
        }
        let leftEvent = KeyEventCore(modifierFlags: [], characters: nil, charactersIgnoringModifiers: nil, keyCode: 123)
        let (left, leftCallback) = InputState.selecting.event(
            eventCore: leftEvent, userAction: .navigation(.left), inputLanguage: .japanese,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false
        )
        guard case .moveSentenceFocus(-1) = left, case .fallthrough = leftCallback else {
            Issue.record("Left must move without committing: \(left), \(leftCallback)")
            return
        }
    }
}

@Suite("Shift temporary English input")
struct TemporaryEnglishInputTests {
    @Test func startsOnlyOnShiftWithASCIILetter() {
        func event(_ text: String, _ modifiers: KeyEventCore.ModifierFlag) -> KeyEventCore {
            .init(modifierFlags: modifiers, characters: text, charactersIgnoringModifiers: text.lowercased(), keyCode: 0)
        }
        #expect(InputState.startsTemporaryEnglishMode(eventCore: event("A", [.shift])))
        #expect(!InputState.startsTemporaryEnglishMode(eventCore: event("a", [])))
        #expect(!InputState.startsTemporaryEnglishMode(eventCore: event("!", [.shift])))
        #expect(!InputState.startsTemporaryEnglishMode(eventCore: event(" ", [.shift])))
        #expect(!InputState.startsTemporaryEnglishMode(eventCore: event("A", [.shift, .command])))
        #expect(!InputState.startsTemporaryEnglishMode(eventCore: event("A", [.shift, .control])))
        #expect(!InputState.startsTemporaryEnglishMode(eventCore: event("A", [.shift, .option])))
    }

    @Test(arguments: [true, false]) func keepsEnglishUntilEnter(liveConversion: Bool) {
        let firstEvent = KeyEventCore(modifierFlags: [.shift], characters: "A", charactersIgnoringModifiers: "a", keyCode: 0)
        let firstAction = UserAction.getUserAction(eventCore: firstEvent, inputLanguage: .english)
        let (first, firstCallback) = InputState.none.event(
            eventCore: firstEvent, userAction: firstAction, inputLanguage: .english,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false,
            temporaryEnglishMode: true
        )
        guard case .appendPieceToMarkedText(let firstPieces) = first,
              case .transition(.composing) = firstCallback else {
            Issue.record("Expected temporary composing state")
            return
        }
        #expect(firstPieces.inputString() == "A")
        let nextEvent = KeyEventCore(modifierFlags: [], characters: "p", charactersIgnoringModifiers: "p", keyCode: 35)
        let (next, nextCallback) = InputState.composing.event(
            eventCore: nextEvent, userAction: UserAction.getUserAction(eventCore: nextEvent, inputLanguage: .english),
            inputLanguage: .english, liveConversionEnabled: liveConversion, enableDebugWindow: false,
            enableSuggestion: false, temporaryEnglishMode: true
        )
        guard case .appendPieceToMarkedText(let nextPieces) = next, case .fallthrough = nextCallback else {
            Issue.record("Expected continued English composition after releasing Shift")
            return
        }
        #expect(nextPieces.inputString() == "p")
        let (space, _) = InputState.composing.event(
            eventCore: spaceEvent, userAction: .space(prefersFullWidthWhenInput: true), inputLanguage: .english,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false,
            temporaryEnglishMode: true
        )
        guard case .appendToMarkedText(let text) = space else {
            Issue.record("Expected a half-width space")
            return
        }
        #expect(text == " ")
        let enterEvent = KeyEventCore(modifierFlags: [], characters: "\r", charactersIgnoringModifiers: "\r", keyCode: 36)
        let (enter, enterCallback) = InputState.composing.event(
            eventCore: enterEvent, userAction: .enter, inputLanguage: .english,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false,
            temporaryEnglishMode: true
        )
        guard case .commitMarkedText = enter, case .transition(.none) = enterCallback else {
            Issue.record("Expected Enter to commit and leave composition")
            return
        }
        let (ordinary, ordinaryCallback) = InputState.none.event(
            eventCore: firstEvent, userAction: firstAction, inputLanguage: .english,
            liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false
        )
        guard case .insertWithoutMarkedText(let ordinaryText) = ordinary, case .fallthrough = ordinaryCallback else {
            Issue.record("Ordinary English mode should still commit directly")
            return
        }
        #expect(ordinaryText == "A")
    }
}

@Suite("Function key character type conversion")
struct CharacterTypeKeyTests {
    @Test(arguments: [InputState.composing, .previewing, .selecting], [true, false])
    func physicalFunctionKeysStayMarked(state: InputState, liveConversion: Bool) {
        let bindings: [(UInt16, UserAction.Function)] = [(97, .six), (98, .seven), (100, .eight), (101, .nine), (109, .ten)]
        for (keyCode, function) in bindings {
            let event = KeyEventCore(modifierFlags: [], characters: nil, charactersIgnoringModifiers: nil, keyCode: keyCode)
            let userAction = UserAction.getUserAction(eventCore: event, inputLanguage: .japanese)
            let (action, callback) = state.event(
                eventCore: event, userAction: userAction, inputLanguage: .japanese,
                liveConversionEnabled: liveConversion, enableDebugWindow: false, enableSuggestion: false
            )
            guard case .previewCharacterType(let actual) = action, case .transition(let next) = callback else {
                Issue.record("F-key must preview, not submit")
                return
            }
            #expect(actual == function)
            #expect(next == (state == .selecting ? .selecting : .composing))
        }
    }

    @Test func escapeRestoresCompositionAndEnterCommits() {
        let event = KeyEventCore(modifierFlags: [], characters: nil, charactersIgnoringModifiers: nil, keyCode: 53)
        let (escape, escapeCallback) = InputState.composing.event(
            eventCore: event, userAction: .escape, inputLanguage: .japanese,
            liveConversionEnabled: false, enableDebugWindow: false, enableSuggestion: false, characterTypeConversionActive: true
        )
        guard case .hideCandidateWindow = escape, case .transition(.composing) = escapeCallback else {
            Issue.record("Escape must restore original composition")
            return
        }
        let (enter, enterCallback) = InputState.composing.event(
            eventCore: event, userAction: .enter, inputLanguage: .japanese,
            liveConversionEnabled: false, enableDebugWindow: false, enableSuggestion: false, characterTypeConversionActive: true
        )
        guard case .commitMarkedText = enter, case .transition(.none) = enterCallback else {
            Issue.record("Enter must commit the preview")
            return
        }
        let (number, numberCallback) = InputState.selecting.event(
            eventCore: event, userAction: .number(.one), inputLanguage: .japanese,
            liveConversionEnabled: false, enableDebugWindow: false, enableSuggestion: false, characterTypeConversionActive: true
        )
        guard case .commitMarkedTextAndAppendPieceToMarkedText(let pieces) = number, case .transition(.composing) = numberCallback else {
            Issue.record("Hidden candidate list must not consume number keys")
            return
        }
        #expect(pieces.inputString() == "1")
    }
}
