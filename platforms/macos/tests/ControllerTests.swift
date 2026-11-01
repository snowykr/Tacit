import Cocoa
import InputMethodKit

private final class TestTacitController: TacitController {
    var simulatedSecureInputEnabled = false

    override func secureInputEnabled() -> Bool {
        simulatedSecureInputEnabled
    }
}

@main
@MainActor
struct ControllerTests {
    private static let romanKeys = "dkssudgktpdy"
    private static let koreanText = "안녕하세요"

    static func main() {
        let environment = ProcessInfo.processInfo.environment
        precondition(environment["TACIT_TEST_HOME"] != nil && environment["TACIT_TEST_HOME"] == environment["HOME"], "run through platforms/macos/test.sh with an owned isolated HOME")
        _ = NSApplication.shared
        let cases: [(String, () -> Void)] = [
            ("ordinary_prefixed", testPrefixedTypingSpaceAndPostCommitCorrection),
            ("ordinary_owned_echo", testOwnedMarkSkipsHostEchoAndRangeReads),
            ("ordinary_isolation", testIndependentControllerLifecycles),
            ("ordinary_reentrancy", testCommitIsSingleUseUnderReentrancy),
            ("unknown_coordinates", testUnknownCoordinatesCannotAuthorizeReplacement),
            ("secure_input", testSecureInputDoesNotReadOrConsume),
            ("reconversion_boundary", test_reconversion_boundary_reopensEarlierWordWithExactNativeMark),
            ("historical_cancel_confirm_cycle", testHistoricalCancelConfirmAndCycle),
            ("historical_english", testEnglishHistoricalAlternative),
            ("historical_commit_flip", testSameFieldCommitAndImmediateFlipCapture),
            ("historical_failures", testHistoricalFailures),
            ("historical_secure_reentrancy", testHistoricalSecureAndReentrancy),
            ("historical_isolation", testHistoricalControllerIsolation),
            ("historical_textview", testDisposableTextViewReconversion),
            ("historical_imk_selection", testIMKMarkedSelectionPreservesCancelAndConfirm),
            ("historical_owned_mark_proof", testHistoricalOwnedMarkProof),
            ("historical_owned_mark_negatives", testHistoricalOwnedMarkNegatives),
            ("read_reentrancy", testOrdinaryReadReentrancy),
            ("replacement_read_reentrancy", testReplacementReadReentrancy),
            ("historical_read_reentrancy", testHistoricalReadReentrancy),
            ("capture_read_reentrancy", testCaptureReadReentrancy),
            ("lifecycle_read_reentrancy", testLifecycleReadReentrancy),
            ("empty_mark_bounds", testEmptyMarkBounds)
        ]
        let filter = environment["TACIT_TEST_FILTER"]
        precondition(filter == nil || cases.contains { $0.0 == filter }, "unknown TACIT_TEST_FILTER")
        for (name, test) in cases where filter == nil || filter == name {
            FileHandle.standardError.write(Data("Controller test: \(name)\n".utf8))
            test()
        }
        print("Controller tests passed.")
    }

    private static func testPrefixedTypingSpaceAndPostCommitCorrection() {
        let prefix = String(repeating: "😀", count: 40) + String(repeating: "가", count: 40)
        let prefixLength = prefix.utf16.count
        let client = RecordingClient(text: prefix)
        let controller = makeController(client)
        controller.activateServer(client)

        for (index, key) in romanKeys.enumerated() {
            let consumed = press(String(key), keyCode: 0, controller: controller, client: client)
            precondition(consumed, "letter \(key) at index \(index) must be consumed while composing")
            if index == 0 {
                expectRange(client.lastSubstringRange, NSRange(location: prefixLength - 64, length: 64), "initial context window must report its true UTF-16 origin")
            }
        }
        expectMark(client, at: prefixLength, text: koreanText, "Korean preview after prefixed typing")
        precondition(client.documentText == prefix + koreanText, "native marked preview must replace text at the document caret")

        let consumedSpace = press(" ", keyCode: 49, controller: controller, client: client)
        precondition(!consumedSpace, "the host must receive Space after the input method commits the word")
        precondition(client.insertTextCallCount == 1, "the input method commits only its word before host Space insertion")
        client.typeText(" ")
        precondition(client.documentText == prefix + koreanText + " ", "the host inserts the unconsumed Space exactly once")
        precondition(client.nativeMarkedRange.location == NSNotFound, "Space must end the native mark")

        let documentBeforeCorrection = client.documentText
        let documentLength = documentBeforeCorrection.utf16.count
        let corrected = press("\u{1b}", keyCode: 53, controller: controller, client: client)
        precondition(corrected, "Esc must flip the just-committed word when its document origin is trusted")
        expectRange(client.lastSubstringRange, NSRange(location: documentLength - 64, length: 64), "post-commit context must reread the true trailing document window")
        precondition(client.documentText == prefix + romanKeys + " ", "post-commit Esc must replace Korean with the original raw keys and retain the host Space")
        precondition(client.nativeMarkedRange.location == NSNotFound, "post-commit correction must leave no native mark")
    }

    private static func testOwnedMarkSkipsHostEchoAndRangeReads() {
        let prefix = "existing text:"
        let client = RecordingClient(text: prefix)
        let controller = makeController(client)
        controller.activateServer(client)

        let first = press(String(romanKeys.first!), keyCode: 0, controller: controller, client: client)
        precondition(first, "first composition key must be consumed")
        let selectionReads = client.selectionReadCount
        let markReads = client.markedRangeReadCount
        let substringReads = client.substringReadCount
        precondition(substringReads == 1, "the first key may read the document once before this controller owns a mark")

        for key in romanKeys.dropFirst() {
            precondition(press(String(key), keyCode: 0, controller: controller, client: client), "owned composition key must be consumed")
            precondition(client.selectionReadCount == selectionReads, "owned composition must not read host selection, even when it lies about relative coordinates")
            precondition(client.markedRangeReadCount == markReads, "owned composition must not read host mark range")
            precondition(client.substringReadCount == substringReads, "owned composition must not read the host's wrong text echo")
        }
        expectMark(client, at: prefix.utf16.count, text: koreanText, "owned mark must retain its absolute native range")
        precondition(client.documentText == prefix + koreanText, "host echo behavior must not disturb the native marked document")
    }

    private static func testIndependentControllerLifecycles() {
        let clientA = RecordingClient(text: "A:")
        let clientB = RecordingClient(text: "B:")
        let controllerA = makeController(clientA)
        let controllerB = makeController(clientB)
        controllerA.activateServer(clientA)
        precondition(press("d", keyCode: 0, controller: controllerA, client: clientA), "controller A should start its own mark")
        let markA = clientA.nativeMarkedRange
        precondition(markA.location != NSNotFound, "controller A must produce an actual native mark")
        let textA = clientA.documentText
        controllerB.activateServer(clientB)
        expectRange(clientA.nativeMarkedRange, markA, "activating B must not clear A's native mark")
        precondition(clientA.documentText == textA && clientA.insertTextCallCount == 0, "activating B must not commit or mutate A")
        precondition(press("g", keyCode: 0, controller: controllerB, client: clientB), "controller B should start an independent mark")

        let markB = clientB.nativeMarkedRange
        precondition(markB.location != NSNotFound, "controller B must produce an actual native mark")
        let textB = clientB.documentText
        for key in "kssud" {
            precondition(press(String(key), keyCode: 0, controller: controllerA, client: clientA), "A must continue its engine state after B activates")
        }
        expectMark(clientA, at: 2, text: "안녕", "A's interrupted dkssud sequence must remain intact")
        precondition(clientA.documentText == "A:안녕", "B activation must not reset or contaminate A's engine")
        expectRange(clientB.nativeMarkedRange, markB, "continuing A must not modify B's native mark")
        precondition(clientB.documentText == textB && clientB.insertTextCallCount == 0, "continuing A must not alter B")

        controllerA.deactivateServer(clientA)
        precondition(clientA.nativeMarkedRange.location == NSNotFound, "deactivating A must commit and clear A's mark")
        precondition(clientA.insertTextCallCount == 1, "deactivating A commits its mark once")
        expectRange(clientB.nativeMarkedRange, markB, "deactivating A must not clear B's native mark")
        precondition(clientB.documentText == textB && clientB.insertTextCallCount == 0, "deactivating A must not commit or mutate B")

        for key in "ksrnr" {
            precondition(press(String(key), keyCode: 0, controller: controllerB, client: clientB), "B must continue its engine state after A deactivates")
        }
        expectMark(clientB, at: 2, text: "한국", "B's interrupted gksrnr sequence must remain intact")
        precondition(clientB.documentText == "B:한국", "A deactivation must not reset or contaminate B's engine")
        precondition(clientA.documentText == "A:안녕" && clientA.insertTextCallCount == 1, "continuing B must not alter A's committed text")

        controllerB.deactivateServer(clientB)
        precondition(clientB.nativeMarkedRange.location == NSNotFound, "deactivating B must commit and clear B's own mark")
        precondition(clientB.insertTextCallCount == 1, "deactivating B commits its mark once")
    }

    private static func testCommitIsSingleUseUnderReentrancy() {
        let prefix = "commit:"
        let client = RecordingClient(text: prefix)
        let controller = makeController(client)
        controller.activateServer(client)
        for key in romanKeys {
            precondition(press(String(key), keyCode: 0, controller: controller, client: client), "composition key must be consumed before commit")
        }
        let marked = nativeMarkedText(client)
        precondition(marked == koreanText, "commit fixture must hold the expected Korean native mark")

        var reentrantCallbacks = 0
        client.setInsertTextCallback {
            reentrantCallbacks += 1
            controller.commitComposition(client)
        }
        controller.commitComposition(client)
        client.setInsertTextCallback(nil)

        precondition(reentrantCallbacks == 1, "the native insert callback must reenter commit exactly once")
        precondition(client.insertTextCallCount == 1, "clearing owned composition before insert must prevent a duplicate native commit")
        precondition(client.nativeMarkedRange.location == NSNotFound, "commit must actually clear the client's native mark")
        precondition(client.documentText == prefix + marked, "reentrant commit must preserve exactly one committed copy")
    }

    private static func testUnknownCoordinatesCannotAuthorizeReplacement() {
        let prefix = String(repeating: "기록", count: 24)
        let client = RecordingClient(text: prefix)
        client.setCoordinatesUnavailable(true)
        let controller = makeController(client)
        controller.activateServer(client)

        for key in romanKeys {
            precondition(press(String(key), keyCode: 0, controller: controller, client: client), "keys must still compose when host document coordinates are unavailable")
        }
        let mark = nativeMarkedText(client)
        precondition(mark == koreanText, "unknown-coordinate fixture must compose the Korean word")
        precondition(client.nativeMarkedRange.location != NSNotFound, "native client retains its internal mark despite hiding coordinates")

        precondition(!press(" ", keyCode: 49, controller: controller, client: client), "host must receive Space after commit")
        client.typeText(" ")
        let committed = prefix + koreanText + " "
        precondition(client.documentText == committed, "unknown-coordinate commit and host Space must preserve the document")
        precondition(client.insertTextCallCount == 1, "Space commits the mark once before unknown-coordinate correction is attempted")

        let corrected = press("\u{1b}", keyCode: 53, controller: controller, client: client)
        precondition(!corrected, "unknown document coordinates must not authorize a post-commit range replacement")
        precondition(client.documentText == committed, "unknown coordinates must leave the committed document untouched")
        precondition(client.insertTextCallCount == 1 && client.nativeMarkedRange.location == NSNotFound, "unknown-origin Esc must not issue a replacement or recreate a mark")
        precondition(client.substringReadCount == 0, "unavailable coordinates must never trigger a substring read")
    }

    private static func testSecureInputDoesNotReadOrConsume() {
        let client = RecordingClient(text: "secure field")
        let controller = makeController(client)
        controller.activateServer(client)
        client.resetReadCounts()
        controller.simulatedSecureInputEnabled = true

        let consumed = press("d", keyCode: 0, controller: controller, client: client)
        precondition(!consumed, "secure input must pass the key through without engine consumption")
        precondition(client.selectionReadCount == 0 && client.markedRangeReadCount == 0 && client.substringReadCount == 0, "secure input must not query any host text context")
        precondition(client.documentText == "secure field" && client.insertTextCallCount == 0 && client.setMarkedTextCallCount == 0, "secure input must not alter text or set a mark")

        controller.simulatedSecureInputEnabled = false
        precondition(press("d", keyCode: 0, controller: controller, client: client), "controlled non-secure input must resume normal engine handling")
        precondition(client.nativeMarkedRange.location == "secure field".utf16.count, "non-secure handling must create a native mark at the caret")
    }

    private static func test_reconversion_boundary_reopensEarlierWordWithExactNativeMark() {
        let prefix = "앞😀 "
        let client = RecordingClient(text: prefix)
        client.setConformingRangeReadEchoes(true)
        let controller = makeController(client)
        controller.activateServer(client)

        for keys in ["dkssud", "hello"] {
            for key in keys {
                precondition(press(String(key), keyCode: 0, controller: controller, client: client), "ordinary letters must compose through Controller.handle")
            }
            precondition(!press(" ", keyCode: 49, controller: controller, client: client), "the host must insert each passed-through Space")
            client.typeText(" ")
            precondition(client.nativeMarkedRange.location == NSNotFound, "each typed word must really be committed before navigation")
        }
        precondition(client.documentText == prefix + "안녕 hello ", "the fixture must contain two committed owned words")

        let start = prefix.utf16.count
        client.setSelection(NSRange(location: start + 1, length: 0))
        expectRange(client.selectedRange(), NSRange(location: start + 1, length: 0), "navigation must place a collapsed caret inside the first word")
        let consumed = press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift])
        precondition(consumed, "Shift+Esc must reopen the earlier owned word through Controller.handle")

        expectRange(client.nativeMarkedRange, NSRange(location: start, length: "dkssud".utf16.count), "the actual native mark must cover only dkssud")
        expectMark(client, at: start, text: "dkssud", "historical reopening must produce a real native mark")
        precondition(client.documentText == prefix + "dkssud hello ", "the later word and both spaces must survive the length-changing replacement")
        expectRange(client.selectedRange(), NSRange(location: start + "dkssud".utf16.count, length: 0), "the collapsed caret must end before the retained delimiter, not after the suffix")
    }

    private static func historicalFixture(textView: Bool = false) -> (RecordingClient, TestTacitController, Int) {
        // Every fixture starts with deterministic synthetic learning. The process-level
        // guard above makes this path an explicitly owned disposable test directory.
        let home = ProcessInfo.processInfo.environment["TACIT_TEST_HOME"]!
        let lexicon = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/tacit/lexicon.json")
        if FileManager.default.fileExists(atPath: lexicon.path) { try! FileManager.default.removeItem(at: lexicon) }
        let prefix = "앞😀 "
        let client = textView ? RecordingClient(textViewText: prefix) : RecordingClient(text: prefix)
        client.setConformingRangeReadEchoes(true)
        let controller = makeController(client)
        controller.activateServer(client)
        for keys in ["dkssud", "hello"] {
            for key in keys {
                precondition(press(String(key), keyCode: 0, controller: controller, client: client))
            }
            precondition(!press(" ", keyCode: 49, controller: controller, client: client))
            client.typeText(" ")
        }
        // Observe the second host delimiter before navigating away from its caret.
        precondition(!press("", keyCode: 123, controller: controller, client: client))
        let start = prefix.utf16.count
        client.setSelection(NSRange(location: start + 1, length: 0))
        return (client, controller, start)
    }

    private static func openHistorical(_ client: RecordingClient, _ controller: TestTacitController, _ start: Int, file: StaticString = #file, line: UInt = #line) {
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]), "historical ShiftEsc must consume; document=\(client.documentText), selected=\(NSStringFromRange(client.selectedRange())), marked=\(NSStringFromRange(client.nativeMarkedRange))", file: file, line: line)
        expectMark(client, at: start, text: "dkssud", "historical open must really mark the word")
        expectRange(client.selectedRange(), NSRange(location: start + 6, length: 0), "open caret before delimiter")
        precondition(client.documentText == "앞😀 dkssud hello ")
    }

    private static func testHistoricalCancelConfirmAndCycle() {
        let (client, controller, start) = historicalFixture()
        openHistorical(client, controller, start)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectMark(client, at: start, text: "안녕", "cycle returns to distinct Korean rendering")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 안녕 hello " && client.nativeMarkedRange.location == NSNotFound)
        expectRange(client.selectedRange(), NSRange(location: start + 2, length: 0), "cancel caret before preserved space")
        client.setSelection(NSRange(location: start + 1, length: 0))
        openHistorical(client, controller, start)
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.documentText == "앞😀 dkssud hello " && client.nativeMarkedRange.location == NSNotFound)
        expectRange(client.selectedRange(), NSRange(location: start + 6, length: 0), "confirm caret before preserved space")

        // Other keys first confirm, then dispatch exactly once into ordinary composition.
        client.setSelection(NSRange(location: start + 1, length: 0))
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        let inserts = client.insertTextCallCount
        precondition(press("d", keyCode: 0, controller: controller, client: client))
        precondition(client.insertTextCallCount == inserts + 1, "other key confirms only once")
        precondition(client.documentText.hasSuffix(" hello "), "original event never rewrites the suffix")
    }

    private static func testEnglishHistoricalAlternative() {
        let (client, controller, start) = historicalFixture()
        let englishStart = start + "안녕 ".utf16.count
        client.setSelection(NSRange(location: englishStart + 1, length: 0))
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectMark(client, at: englishStart, text: "ㅗ디ㅣㅐ", "hello must retain its Korean alternative even with Japanese enabled")
        precondition(client.documentText == "앞😀 안녕 ㅗ디ㅣㅐ ")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 안녕 hello " && client.nativeMarkedRange.location == NSNotFound)
    }

    private static func testSameFieldCommitAndImmediateFlipCapture() {
        let (client, controller, start) = historicalFixture()
        // Ordinary commitComposition retains already captured words in the same field.
        controller.commitComposition(client)
        openHistorical(client, controller, start)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))

        client.setSelection(NSRange(location: client.documentText.utf16.count, length: 0))
        for key in "gksrmf" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        let wordStart = "앞😀 안녕 hello ".utf16.count
        controller.commitComposition(client)
        precondition(client.documentText == "앞😀 안녕 hello 한글" && client.nativeMarkedRange.location == NSNotFound)
        client.setSelection(NSRange(location: wordStart + 1, length: 0))
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectMark(client, at: wordStart, text: "gksrmf", "direct ordinary commit must be captured after its native insert")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))

        client.setSelection(NSRange(location: client.documentText.utf16.count, length: 0))
        precondition(!press(" ", keyCode: 49, controller: controller, client: client)); client.typeText(" ")
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        precondition(!press(" ", keyCode: 49, controller: controller, client: client)); client.typeText(" ")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client), "ordinary adjacent Esc still flips the latest commit")
        precondition(client.documentText.hasSuffix(" dkssud ") && client.nativeMarkedRange.location == NSNotFound)
        let flippedStart = client.documentText.utf16.count - 7
        client.setSelection(NSRange(location: flippedStart + 1, length: 0))
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectMark(client, at: flippedStart, text: "안녕", "an immediate flip must update its existing historical occurrence")
    }

    private static func testHistoricalFailures() {
        for failure in ["selection", "changed", "access", "actual", "partial", "mark"] {
            let (client, controller, start) = historicalFixture()
            switch failure {
            case "selection": client.setSelection(NSRange(location: start, length: 1))
            case "changed":
                client.setSelection(NSRange(location: start, length: 1)); client.typeText("나")
                client.setSelection(NSRange(location: start + 1, length: 0))
            case "access": client.setDocumentAccessSupported(false)
            case "actual": client.setWrongActualRange(true)
            case "partial": client.setPartialDocumentReads(true)
            default: client.setIgnoreRangedMarkedText(true)
            }
            let text = client.documentText
            _ = press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift])
            precondition(client.documentText == text, "\(failure) must not replace the document")
            precondition(client.nativeMarkedRange.location == NSNotFound, "\(failure) must not claim a native mark")
            client.setIgnoreRangedMarkedText(false)
            client.setWrongActualRange(false)
            client.setPartialDocumentReads(false)
            client.setDocumentAccessSupported(true)
            let marks = client.setMarkedTextCallCount
            _ = press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift])
            precondition(client.setMarkedTextCallCount == marks, "failed ownership must not revive from a matching echo")
        }
        let (client, controller, start) = historicalFixture()
        openHistorical(client, controller, start)
        client.setIgnoreRangedInsertText(true)
        let inserts = client.insertTextCallCount
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.insertTextCallCount == inserts + 1 && client.documentText == "앞😀 dkssud hello ")
        let marks = client.setMarkedTextCallCount
        _ = press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift])
        precondition(client.setMarkedTextCallCount == marks, "rejected insert leaves no reusable transaction")

        let (stale, staleController, staleStart) = historicalFixture()
        openHistorical(stale, staleController, staleStart)
        stale.setConformingRangeReadEchoes(false)
        let staleInserts = stale.insertTextCallCount
        precondition(press("d", keyCode: 0, controller: staleController, client: stale), "uncertain confirm consumes the original event")
        precondition(stale.insertTextCallCount == staleInserts && stale.documentText == "앞😀 dkssud hello ", "stale mark echoes cannot authorize confirm or dispatch a letter")
    }

    private static func testHistoricalSecureAndReentrancy() {
        do {
            let (client, controller, start) = historicalFixture()
            openHistorical(client, controller, start)
            client.resetReadCounts()
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            controller.simulatedSecureInputEnabled = true
            precondition(!press("d", keyCode: 0, controller: controller, client: client))
            controller.commitComposition(client)
            precondition(client.selectionReadCount == 0 && client.markedRangeReadCount == 0 && client.substringReadCount == 0 && client.lengthReadCount == 0)
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "secure teardown must not mutate the native mark")
        }
        do {
            let (client, controller, start) = historicalFixture()
            let inserts = client.insertTextCallCount
            client.setMarkedTextCallback { controller.commitComposition(client) }
            openHistoricalReentrant(client, controller, start)
            client.setMarkedTextCallback(nil)
            precondition(client.nativeMarkedRange.location == NSNotFound, "reentrant commit is coalesced after mark acknowledgement")
            precondition(client.insertTextCallCount == inserts + 1, "opening reentrant commit performs one final ranged insert")
        }
        do {
            let (client, controller, start) = historicalFixture()
            openHistorical(client, controller, start)
            let inserts = client.insertTextCallCount
            client.setMarkedTextCallback { controller.commitComposition(client) }
            precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
            client.setMarkedTextCallback(nil)
            precondition(client.documentText == "앞😀 안녕 hello " && client.nativeMarkedRange.location == NSNotFound)
            precondition(client.insertTextCallCount == inserts + 1, "cycle reentry coalesces a single successful confirmation")
        }
        do {
            let (client, controller, start) = historicalFixture()
            openHistorical(client, controller, start)
            let inserts = client.insertTextCallCount
            client.setInsertTextCallback { controller.commitComposition(client) }
            precondition(press("\r", keyCode: 36, controller: controller, client: client))
            client.setInsertTextCallback(nil)
            precondition(client.insertTextCallCount == inserts + 1, "final insert reentry must not insert again")
            precondition(client.nativeMarkedRange.location == NSNotFound && client.documentText == "앞😀 dkssud hello ")
        }
    }

    private static func openHistoricalReentrant(_ client: RecordingClient, _ controller: TestTacitController, _ start: Int) {
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        precondition(client.documentText == "앞😀 dkssud hello ")
        expectRange(client.selectedRange(), NSRange(location: start + 6, length: 0), "reentrant commit retains exact caret")
    }

    private static func testHistoricalControllerIsolation() {
        let (a, controllerA, startA) = historicalFixture()
        let (b, controllerB, startB) = historicalFixture()
        openHistorical(a, controllerA, startA)
        openHistorical(b, controllerB, startB)
        controllerA.deactivateServer(a)
        precondition(a.nativeMarkedRange.location == NSNotFound)
        expectMark(b, at: startB, text: "dkssud", "deactivating A must not touch B's historical mark")
        precondition(press("\u{1b}", keyCode: 53, controller: controllerB, client: b))
        precondition(b.documentText == "앞😀 안녕 hello ")
    }

    private static func testDisposableTextViewReconversion() {
        let (client, controller, start) = historicalFixture(textView: true)
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange, documentLength: client.documentText.utf16.count), "real NSTextView must have no active composition before opening")
        openHistorical(client, controller, start)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectMark(client, at: start, text: "안녕", "real NSTextView cycle must replace only the owned word")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 안녕 hello ", "NSTextView cancel must preserve original word and suffix")
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange, documentLength: client.documentText.utf16.count))
        expectRange(client.selectedRange(), NSRange(location: start + 2, length: 0), "NSTextView cancels before untouched suffix")
        client.setSelection(NSRange(location: start + 1, length: 0))
        openHistorical(client, controller, start)
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.documentText == "앞😀 dkssud hello ")
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange, documentLength: client.documentText.utf16.count))
        expectRange(client.selectedRange(), NSRange(location: start + 6, length: 0), "NSTextView confirms before untouched suffix")
    }

    private static func testIMKMarkedSelectionPreservesCancelAndConfirm() {
        let (client, controller, start) = historicalFixture(textView: true)
        client.setPlainMarkedTextSelectsWholeString(true)
        openHistorical(client, controller, start)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 안녕 hello ", "Esc must cancel the acknowledged native mark, never pass through as document text")
        expectRange(client.selectedRange(), NSRange(location: 6, length: 0), "cancel must restore the original UTF-16 caret")
        client.setSelection(NSRange(location: 5, length: 0))
        openHistorical(client, controller, 4)
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.documentText == "앞😀 dkssud hello ")
        expectRange(client.selectedRange(), NSRange(location: 10, length: 0), "confirm must end before the unchanged delimiter/suffix")
    }

    private static func ownedMarkFixture() -> (RecordingClient, TestTacitController, Int) {
        // Both words are captured by the real controller before enabling the proxy
        // fault. The second owned word is later text that must remain untouched.
        let (client, controller, start) = historicalFixture(textView: true)
        precondition(start == 4 && client.documentText == "앞😀 안녕 hello ")
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange, documentLength: 13))
        let nativeMark = client.nativeMarkedRange
        expectRange(client.nativeSelection, NSRange(location: 5, length: 0), "preopening native caret")
        client.setOffsetActiveProxyMarkedRange(true)
        expectRange(client.nativeMarkedRange, nativeMark, "enabling proxy fault cannot create or move a host mark")
        expectRange(client.markedRange(), nativeMark, "inactive proxy mark remains unchanged")
        expectRange(client.nativeSelection, NSRange(location: 5, length: 0), "proxy fault cannot move the host caret")
        precondition(client.documentText == "앞😀 안녕 hello ")
        return (client, controller, start)
    }

    private static func expectOwnedHostMark(_ client: RecordingClient, text: String, _ message: String) {
        let expectedDocument = "앞😀 " + text + " hello "
        let range = NSRange(location: 4, length: text.utf16.count)
        expectRange(client.nativeMarkedRange, range, "\(message): actual NSTextView mark")
        expectMark(client, at: 4, text: text, "\(message): actual marked text")
        expectRange(client.nativeSelection, NSRange(location: NSMaxRange(range), length: 0), "\(message): actual caret before suffix")
        expectRange(client.selectedRange(), client.nativeSelection, "\(message): selection echo is not offset")
        expectRange(client.markedRange(), NSRange(location: 5, length: range.length), "\(message): only the proxy mark is offset")
        precondition(client.documentText == expectedDocument, "\(message): exact prefix, word and later text")
        precondition(client.length() == expectedDocument.utf16.count, "\(message): authoritative document length")
        let whole = NSRange(location: 0, length: expectedDocument.utf16.count)
        var actual = NSRange(location: NSNotFound, length: NSNotFound)
        precondition(client.string(from: whole, actualRange: &actual) == expectedDocument, "\(message): real host read contents")
        expectRange(actual, whole, "\(message): real host read coordinates")
    }

    private static func expectOwnedHostSettlement(_ client: RecordingClient, text: String, _ message: String) {
        let expectedDocument = "앞😀 " + text + " hello "
        precondition(client.documentText == expectedDocument, "\(message): exact settled document")
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange, documentLength: expectedDocument.utf16.count), "\(message): actual host mark must be absent")
        expectRange(client.markedRange(), client.nativeMarkedRange, "\(message): absent proxy mark is never offset")
        expectRange(client.nativeSelection, NSRange(location: 4 + text.utf16.count, length: 0), "\(message): actual settled caret before suffix")
        expectRange(client.selectedRange(), client.nativeSelection, "\(message): exact selection echo")
        precondition(client.length() == expectedDocument.utf16.count, "\(message): exact settled length")
    }

    private static func testHistoricalOwnedMarkProof() {
        let (client, controller, start) = ownedMarkFixture()
        openHistorical(client, controller, start)
        expectOwnedHostMark(client, text: "dkssud", "open with actual {4,6}, proxy {5,6}, caret 10")
        // On f5b9aee the host is already correct above, but proxy equality discards
        // ownership. This cycle must fail behaviorally there, not in fixture setup.
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectOwnedHostMark(client, text: "안녕", "cycle with actual {4,2}, proxy {5,2}, caret 6")
        let beforeCancel = client.insertTextCallCount
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.insertTextCallCount == beforeCancel + 1, "cancel must settle with exactly one real insert")
        expectOwnedHostSettlement(client, text: "안녕", "cancel")

        client.setSelection(NSRange(location: 5, length: 0))
        openHistorical(client, controller, start)
        expectOwnedHostMark(client, text: "dkssud", "reopen after cancel")
        let beforeConfirm = client.insertTextCallCount
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.insertTextCallCount == beforeConfirm + 1, "confirm must settle exactly once")
        expectOwnedHostSettlement(client, text: "dkssud", "confirm")

        // Reopen the now-Latin occurrence, cycle all the way back to its starting
        // rendering and confirm: a full loop must preserve the exact actual host.
        client.setSelection(NSRange(location: 5, length: 0))
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectOwnedHostMark(client, text: "안녕", "full loop open")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        expectOwnedHostMark(client, text: "dkssud", "full loop return")
        let beforeLoopConfirm = client.insertTextCallCount
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.insertTextCallCount == beforeLoopConfirm + 1)
        expectOwnedHostSettlement(client, text: "dkssud", "full loop confirm")
    }

    private static func expectNoHistoricalEdits(_ client: RecordingClient, _ controller: TestTacitController, _ message: String) {
        let text = client.documentText
        let mark = client.nativeMarkedRange
        let selection = client.nativeSelection
        let marks = client.setMarkedTextCallCount
        let inserts = client.insertTextCallCount
        // A failed transaction cannot be resurrected by gestures or lifecycle
        // settlement. Do not dispatch an ordinary letter into an unowned mark.
        _ = press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift])
        _ = press("\u{1b}", keyCode: 53, controller: controller, client: client)
        controller.commitComposition(client)
        precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "\(message): no fallback or compensating edit")
        precondition(client.documentText == text, "\(message): no subsequent document edit")
        expectRange(client.nativeMarkedRange, mark, "\(message): no subsequent actual mark change")
        expectRange(client.nativeSelection, selection, "\(message): no subsequent actual selection change")
    }

    private static func testHistoricalOwnedMarkNegatives() {
        testHistoricalActualMisplacedMarkRefuses()
        testHistoricalActualBadSelectionRefuses()
        testHistoricalOutsideContextCallbackRefuses()
        testHistoricalIgnoredRangedOperationsRefuse()
        testHistoricalPreopeningForeignMarkRefuses()
    }

    private static func testHistoricalActualMisplacedMarkRefuses() {
        let (client, controller, _) = ownedMarkFixture()
        client.setMisplaceRangedMarkedText(true)
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts, "misplaced open must stop after one attempted mark")
        // The real target is {5,2}, not merely false metadata: it replaces 녕 +
        // the delimiter, changes the actual text/caret and grows length 13 to 17.
        precondition(client.documentText == "앞😀 안dkssudhello " && client.length() == 17)
        expectRange(client.nativeMarkedRange, NSRange(location: 5, length: 6), "actual misplaced host mark")
        expectRange(client.markedRange(), NSRange(location: 6, length: 6), "proxy offset remains independent of actual misplacement")
        expectRange(client.nativeSelection, NSRange(location: 11, length: 0), "actual misplaced host caret")
        client.setMisplaceRangedMarkedText(false)
        expectNoHistoricalEdits(client, controller, "actual misplaced mark refusal")
    }

    private static func testHistoricalActualBadSelectionRefuses() {
        let (client, controller, _) = ownedMarkFixture()
        client.setWrongMarkedTextSelection(true)
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        precondition(client.documentText == "앞😀 dkssud hello " && client.length() == 17)
        expectRange(client.nativeMarkedRange, NSRange(location: 4, length: 6), "bad selection follows a real correctly placed mark")
        expectRange(client.nativeSelection, NSRange(location: 4, length: 6), "bad selection is a real host selection change, not a proxy mark offset")
        expectRange(client.markedRange(), NSRange(location: 5, length: 6), "bad selection leaves the independent proxy offset unchanged")
        precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
        client.setWrongMarkedTextSelection(false)
        expectNoHistoricalEdits(client, controller, "actual bad selection refusal")
    }

    private static func testHistoricalOutsideContextCallbackRefuses() {
        let (client, controller, _) = ownedMarkFixture()
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        var callbackCount = 0
        client.setMarkedTextCallback {
            callbackCount += 1
            // An independent real edit outside the historical word, during native
            // application. Same length preserves offsets but not exact context.
            client.insertText("뒤", replacementRange: NSRange(location: 0, length: 1))
        }
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
        client.setMarkedTextCallback(nil)
        precondition(callbackCount == 1 && client.documentText == "뒤😀 dkssud hello ")
        precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts + 1, "only the attempted mark and injected outside-context edit may run")
        expectNoHistoricalEdits(client, controller, "outside-context callback refusal")
    }

    private static func testHistoricalIgnoredRangedOperationsRefuse() {
        do {
            let (client, controller, _) = ownedMarkFixture()
            client.setIgnoreRangedMarkedText(true)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: [.shift]))
            precondition(client.documentText == "앞😀 안녕 hello ")
            expectRange(client.nativeSelection, NSRange(location: 5, length: 0), "ignored real mark preserves original interior caret")
            precondition(RecentRange.isAbsentMark(client.nativeMarkedRange, documentLength: 13))
            precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
            client.setIgnoreRangedMarkedText(false)
            expectNoHistoricalEdits(client, controller, "ignored ranged mark refusal")
        }
        do {
            let (client, controller, start) = ownedMarkFixture()
            openHistorical(client, controller, start)
            expectOwnedHostMark(client, text: "dkssud", "before ignored ranged insert")
            client.setIgnoreRangedInsertText(true)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            precondition(press("\r", keyCode: 36, controller: controller, client: client))
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts + 1, "failed confirm must attempt one ranged insert only")
            expectOwnedHostMark(client, text: "dkssud", "ignored insert must leave the actual mark active")
            client.setIgnoreRangedInsertText(false)
            expectNoHistoricalEdits(client, controller, "ignored ranged insert refusal requires final mark absence")
        }
    }

    private static func testHistoricalPreopeningForeignMarkRefuses() {
        let (client, controller, _) = ownedMarkFixture()
        // Same text, correct coordinates and interior caret are insufficient: this
        // preexisting host mark was never issued by this controller transaction.
        client.setMarkedText(NSAttributedString(string: "안녕"), selectionRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 4, length: 2))
        precondition(client.documentText == "앞😀 안녕 hello ")
        expectRange(client.nativeMarkedRange, NSRange(location: 4, length: 2), "preopening foreign actual mark")
        expectRange(client.nativeSelection, NSRange(location: 5, length: 0), "preopening foreign interior caret")
        expectRange(client.markedRange(), NSRange(location: 5, length: 2), "preopening foreign proxy echo")
        expectNoHistoricalEdits(client, controller, "preopening foreign mark must strictly refuse")
    }

    /// Schedule the existing one-shot fixture callback at a particular external getter.
    private static func onRead(_ client: RecordingClient, number: Int, _ callback: @escaping () -> Void) {
        precondition(number > 0)
        client.setReadCallback {
            if number == 1 { callback() }
            else { onRead(client, number: number - 1, callback) }
        }
    }

    private static func continueB(_ client: RecordingClient, _ controller: TestTacitController) {
        expectRange(client.nativeMarkedRange, NSRange(location: 2, length: 1), "B must retain its first native mark across stale A unwinding")
        for key in "ksrnr" {
            precondition(press(String(key), keyCode: 0, controller: controller, client: client))
        }
        expectMark(client, at: 2, text: "한국", "B must retain engine state and ownership")
    }

    private static func testOrdinaryReadReentrancy() {
        // Ordinary context reads 1...4; run's first M reads capability/selection/mark at 5...7.
        for read in 1...7 {
            for secure in [false, true] {
                let a = RecordingClient(text: "A:")
                let b = RecordingClient(text: "B:")
                let controller = makeController(a)
                controller.activateServer(a)
                var fired = false
                onRead(a, number: read) {
                    fired = true
                    a.setReadCallback { preconditionFailure("stale/secure ordinary operation continued reading A after getter \(read)") }
                    if secure {
                        controller.simulatedSecureInputEnabled = true
                    } else {
                        controller.activateServer(b)
                        precondition(press("g", keyCode: 0, controller: controller, client: b))
                    }
                }
                _ = press("d", keyCode: 0, controller: controller, client: a)
                precondition(fired, "must exercise ordinary getter \(read)")
                a.setReadCallback(nil)
                precondition(a.documentText == "A:" && a.setMarkedTextCallCount == 0 && a.insertTextCallCount == 0, "interrupted A must never mutate its document")
                if secure {
                    controller.simulatedSecureInputEnabled = false
                    precondition(press("g", keyCode: 0, controller: controller, client: a))
                    for key in "ksrnr" { precondition(press(String(key), keyCode: 0, controller: controller, client: a)) }
                    expectMark(a, at: 2, text: "한국", "secure interruption must discard the earlier engine key")
                } else {
                    precondition(!press("d", keyCode: 0, controller: controller, client: a), "late A events must not discard B")
                    controller.commitComposition(a)
                    continueB(b, controller)
                }
            }
        }
    }

    private static func testReplacementReadReentrancy() {
        // Boundary capture (four), idle snapshot (five), ordinary context (four),
        // then the B/I deletion range's selection and mark getters (14 and 15).
        for read in 14...15 {
            for secure in [false, true] {
                let a = RecordingClient(text: "A:")
                a.setConformingRangeReadEchoes(true)
                let b = RecordingClient(text: "B:")
                let controller = makeController(a)
                controller.activateServer(a)
                for key in romanKeys { precondition(press(String(key), keyCode: 0, controller: controller, client: a)) }
                precondition(!press(" ", keyCode: 49, controller: controller, client: a))
                a.typeText(" ")
                let before = a.documentText
                let inserts = a.insertTextCallCount
                var fired = false
                onRead(a, number: read) {
                    fired = true
                    a.setReadCallback { preconditionFailure("interrupted B/I operation continued reading A") }
                    if secure {
                        controller.simulatedSecureInputEnabled = true
                    } else {
                        controller.activateServer(b)
                        precondition(press("g", keyCode: 0, controller: controller, client: b))
                    }
                }
                _ = press("\u{1b}", keyCode: 53, controller: controller, client: a)
                precondition(fired, "must exercise B/I deletion getter \(read)")
                a.setReadCallback(nil)
                precondition(a.documentText == before && a.insertTextCallCount == inserts, "interrupted range read must not authorize insertion")
                if !secure { continueB(b, controller) }
            }
        }
    }

    private static func testHistoricalReadReentrancy() {
        // Initial and pre-edit snapshots read five getters; the owned post-mark receipt
        // reads four authoritative getters without querying the unreliable proxy mark.
        for read in 1...14 {
            for secure in [false, true] {
                let (a, controller, _) = historicalFixture()
                let b = RecordingClient(text: "B:")
                var fired = false
                var marks = a.setMarkedTextCallCount
                var inserts = a.insertTextCallCount
                onRead(a, number: read) {
                    fired = true
                    marks = a.setMarkedTextCallCount
                    inserts = a.insertTextCallCount
                    a.setReadCallback { preconditionFailure("stale/secure historical operation continued reading A after getter \(read)") }
                    if secure {
                        controller.simulatedSecureInputEnabled = true
                    } else {
                        controller.activateServer(b)
                        precondition(press("g", keyCode: 0, controller: controller, client: b))
                    }
                }
                _ = press("\u{1b}", keyCode: 53, controller: controller, client: a, modifiers: [.shift])
                precondition(fired, "must exercise historical getter \(read)")
                a.setReadCallback(nil)
                precondition(a.setMarkedTextCallCount == marks && a.insertTextCallCount == inserts, "historical interruption must stop subsequent native edits")
                if secure {
                    controller.commitComposition(a)
                    precondition(a.setMarkedTextCallCount == marks && a.insertTextCallCount == inserts, "secure teardown must not finalize/learn the interrupted edit")
                } else {
                    continueB(b, controller)
                }
            }
        }
    }

    private static func testCaptureReadReentrancy() {
        // Exercise the word receipt during I and the deferred host-delimiter receipt.
        for boundary in [false, true] {
            for read in 1...4 {
                for secure in [false, true] {
                    let a = RecordingClient(text: "A:")
                    a.setConformingRangeReadEchoes(true)
                    let b = RecordingClient(text: "B:")
                    let controller = makeController(a)
                    controller.activateServer(a)
                    for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: a)) }
                    if boundary {
                        precondition(!press(" ", keyCode: 49, controller: controller, client: a))
                        a.typeText(" ")
                    }
                    var fired = false
                    var marks = a.setMarkedTextCallCount
                    var inserts = a.insertTextCallCount
                    onRead(a, number: read) {
                        fired = true
                        marks = a.setMarkedTextCallCount
                        inserts = a.insertTextCallCount
                        a.setReadCallback { preconditionFailure("stale/secure capture continued reading A") }
                        if secure {
                            controller.simulatedSecureInputEnabled = true
                        } else {
                            controller.activateServer(b)
                            precondition(press("g", keyCode: 0, controller: controller, client: b))
                        }
                    }
                    _ = press(boundary ? "d" : " ", keyCode: boundary ? 0 : 49, controller: controller, client: a)
                    precondition(fired, "must exercise capture getter \(read)")
                    a.setReadCallback(nil)
                    precondition(a.setMarkedTextCallCount == marks && a.insertTextCallCount == inserts, "interrupted capture must not dispatch another key or mutate")
                    if !secure { continueB(b, controller) }
                }
            }
        }
    }

    private static func testLifecycleReadReentrancy() {
        // Bundle and capability getters during activation must not overwrite reentrant B.
        for read in 1...2 {
            for secure in [false, true] {
                let a = RecordingClient(text: "A:")
                let b = RecordingClient(text: "B:")
                let controller = makeController(a)
                var fired = false
                onRead(a, number: read) {
                    fired = true
                    a.setReadCallback { preconditionFailure("activation continued reading stale/secure A") }
                    if secure {
                        controller.simulatedSecureInputEnabled = true
                    } else {
                        controller.activateServer(b)
                        precondition(press("g", keyCode: 0, controller: controller, client: b))
                    }
                }
                controller.activateServer(a)
                precondition(fired)
                a.setReadCallback(nil)
                precondition(a.setMarkedTextCallCount == 0 && a.insertTextCallCount == 0)
                if secure {
                    precondition(!press("d", keyCode: 0, controller: controller, client: a))
                } else {
                    continueB(b, controller)
                }
            }
        }
        let a = RecordingClient(text: "A:")
        let b = RecordingClient(text: "B:")
        let controller = makeController(a)
        controller.activateServer(a)
        precondition(press("d", keyCode: 0, controller: controller, client: a))
        a.setInsertTextCallback {
            controller.activateServer(b)
            precondition(press("g", keyCode: 0, controller: controller, client: b))
        }
        controller.deactivateServer(a)
        a.setInsertTextCallback(nil)
        precondition(a.insertTextCallCount == 1, "deactivation must commit A only once")
        continueB(b, controller)
        controller.deactivateServer(a)
        controller.commitComposition(a)
        precondition(press("", keyCode: 51, controller: controller, client: b), "late A lifecycle callbacks must preserve B ownership")
        precondition(press("r", keyCode: 0, controller: controller, client: b))
        expectMark(b, at: 2, text: "한국", "B composition must survive stale A lifecycle callbacks")
    }

    private static func testEmptyMarkBounds() {
        let selected = NSRange(location: 1, length: 0)
        func snapshot(_ marked: NSRange) -> RecentSnapshot? {
            RecentSnapshot.read(documentLength: 3, selected: selected, marked: marked) { range, actual in
                actual = range
                return ("abc" as NSString).substring(with: range)
            }
        }
        guard let empty = snapshot(NSRange(location: 3, length: 0)) else {
            preconditionFailure("valid NSTextView empty mark must permit a document snapshot")
        }
        precondition(empty.marked == nil, "valid NSTextView empty mark is absent")
        precondition(snapshot(NSRange(location: 4, length: 0)) == nil, "out-of-document empty marks remain invalid")
        precondition(snapshot(NSRange(location: -1, length: 0)) == nil, "negative empty mark remains invalid")
        precondition(snapshot(NSRange(location: 1, length: 1))?.marked == RecentRange(NSRange(location: 1, length: 1)), "nonempty historical mark remains exact and active")
    }

    private static func makeController(_ client: RecordingClient) -> TestTacitController {
        guard let controller = TestTacitController(server: nil, delegate: nil, client: client) else {
            preconditionFailure("Failed to initialize isolated IMKInputController")
        }
        return controller
    }

    private static func press(_ characters: String, keyCode: UInt16, controller: TestTacitController, client: RecordingClient, modifiers: NSEvent.ModifierFlags = []) -> Bool {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            preconditionFailure("Failed to construct synthetic key event for \(String(reflecting: characters))")
        }
        return controller.handle(event, client: client)
    }

    private static func nativeMarkedText(_ client: RecordingClient) -> String {
        let range = client.nativeMarkedRange
        guard range.location != NSNotFound,
              range.location <= (client.documentText as NSString).length,
              range.length <= (client.documentText as NSString).length - range.location else {
            preconditionFailure("Expected a valid native marked range, got \(NSStringFromRange(range))")
        }
        return (client.documentText as NSString).substring(with: range)
    }

    private static func expectMark(_ client: RecordingClient, at location: Int, text: String, _ message: String) {
        let range = client.nativeMarkedRange
        precondition(range.location == location, "\(message): expected start \(location), got \(NSStringFromRange(range))")
        precondition(nativeMarkedText(client) == text, "\(message): expected \(String(reflecting: text)), got \(String(reflecting: nativeMarkedText(client)))")
    }

    private static func expectRange(_ actual: NSRange, _ expected: NSRange, _ message: String) {
        precondition(actual == expected, "\(message): expected \(NSStringFromRange(expected)), got \(NSStringFromRange(actual))")
    }
}
