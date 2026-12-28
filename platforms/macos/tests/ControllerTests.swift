import Cocoa
import InputMethodKit
import ObjectiveC.runtime

private final class TestTacitController: TacitController {
    var simulatedSecureInputEnabled = false
    var capturesReconversionTimers = false
    var reconversionTimers: [(TimeInterval, () -> Void)] = []
    var committedTextReader: (any CommittedTextReader)?
    var captureReaderCallback: (() -> Void)?
    var capturedReaderBundles: [String] = []

    override func captureCommittedTextReader(expectedBundle: String) -> (any CommittedTextReader)? {
        // Tests never ask the host's AX/TCC state, including when no reader is injected.
        capturedReaderBundles.append(expectedBundle)
        let callback = captureReaderCallback
        captureReaderCallback = nil
        callback?()
        return committedTextReader
    }

    override func scheduleReconversionRead(after delay: TimeInterval, _ action: @escaping () -> Void) {
        if capturesReconversionTimers { reconversionTimers.append((delay, action)) }
        else { super.scheduleReconversionRead(after: delay, action) }
    }

    func fireReconversionTimer() {
        precondition(!reconversionTimers.isEmpty)
        reconversionTimers.removeFirst().1()
    }

    func drainReconversionTimers() {
        var remaining = 8
        while !reconversionTimers.isEmpty {
            precondition(remaining > 0, "retries must be bounded")
            remaining -= 1
            fireReconversionTimer()
        }
    }

    override func secureInputEnabled() -> Bool {
        simulatedSecureInputEnabled
    }
}

/// Reads the real simulated host, independently of frozen IMK protocol echoes.
private final class RecordingCommittedTextReader: CommittedTextReader {
    private let client: RecordingClient
    var available = true // Models original focus/process identity validation rejecting the field.
    var textAvailable = true
    var snapshotText: String?
    var snapshotSelection: NSRange?
    var maximumReadLength: Int?
    var readCallback: (() -> Void)?
    var stringCallback: ((NSRange) -> Void)?
    private(set) var selectionReads = 0
    private(set) var stringReads = 0

    init(_ client: RecordingClient) {
        self.client = client
    }

    func selectedRange() -> NSRange? {
        selectionReads += 1
        let callback = readCallback
        readCallback = nil
        callback?()
        return available ? (snapshotSelection ?? client.nativeSelection) : nil
    }

    func string(in range: NSRange) -> String? {
        stringReads += 1
        let callback = stringCallback
        stringCallback = nil
        callback?(range)
        let text = (snapshotText ?? client.documentText) as NSString
        guard available, textAvailable, RecentRange(range) != nil, range.length <= 4098,
              maximumReadLength.map({ range.length <= $0 }) ?? true,
              range.location <= text.length, range.length <= text.length - range.location else { return nil }
        return text.substring(with: range)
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
            ("held_shift_right_down", testHeldShiftRightDown),
            ("held_shift_threshold_early", testHeldShiftThresholdAndEarlyRight),
            ("held_shift_long_holds", testHeldShiftLongHolds),
            ("held_shift_invalid_ready", testHeldShiftInvalidReady),
            ("held_shift_callback_reset", testHeldShiftCallbackReset),
            ("held_shift_failed_ownership", testHeldShiftFailedOwnership),
            ("held_shift_learning", testHeldShiftLearning),
            ("held_shift_normalized_trace", testHeldShiftNormalizedTrace),
            ("held_shift_normalized_orders", testHeldShiftNormalizedOrders),
            ("held_shift_known_up", testHeldShiftKnownUp),
            ("held_shift_mouse_settlement", testHeldShiftMouseSettlement),
            ("delayed_boundary_mouse_same_word", testDelayedBoundaryMouseSameWord),
            ("held_shift_settlement_interruptions", testHeldShiftSettlementInterruptions),
            ("held_shift_orders", testHeldShiftOrders),
            ("held_shift_current_idle", testHeldShiftCurrentAndIdle),
            ("held_shift_invalid", testHeldShiftInvalid),
            ("held_shift_interruption", testHeldShiftInterruption),
            ("held_shift_lifecycle", testHeldShiftLifecycle),
            ("shift_escape_passthrough", testShiftEscapePassthrough),
            ("shift_typing_shortcuts", testShiftTypingAndShortcuts),
            ("shift_escape_reentrancy", testShiftEscapeReentrancy),
            ("held_shift_event_clock", testHeldShiftEventClock),
            ("held_shift_applying_clock", testHeldShiftApplyingClock),
            ("shift_escape_read_reentrancy", testShiftEscapeReadReentrancy),
            ("backspace_owned_space_first_gesture", testBackspaceOwnedSpaceFirstGesture),
            ("owned_edit_recomposition", testOwnedEditRecomposition),
            ("native_delete_negative_keys", testNativeDeleteNegativeKeys),
            ("native_delete_unowned_spaces", testNativeDeleteUnownedSpaces),
            ("native_delete_postflight_failures", testNativeDeletePostflightFailures),
            ("ordinary_prefixed", testPrefixedTypingSpaceAndPostCommitCorrection),
            ("ordinary_owned_echo", testOwnedMarkSkipsHostEchoAndRangeReads),
            ("ordinary_isolation", testIndependentControllerLifecycles),
            ("ordinary_reentrancy", testCommitIsSingleUseUnderReentrancy),
            ("unknown_coordinates", testUnknownCoordinatesCannotAuthorizeReplacement),
            ("secure_input", testSecureInputDoesNotReadOrConsume),
            ("reconversion_boundary", test_reconversion_boundary_reopensEarlierWordWithExactNativeMark),
            ("adjacent_zero_length_fallback", testAdjacentZeroLengthFallback),
            ("historical_word_end_suffix", testHistoricalWordEndSuffix),
            ("historical_word_end_direct", testHistoricalWordEndDirectCommit),
            ("historical_word_end_single", testHistoricalWordEndSingleLetter),
            ("historical_word_end_neighbors", testHistoricalWordEndNeighbors),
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
            ("capture_same_owner_reentrancy", testCaptureSameOwnerReentrancy),
            ("historical_same_owner_reentrancy", testHistoricalSameOwnerReentrancy),
            ("ordinary_same_owner_reentrancy", testOrdinarySameOwnerReentrancy),
            ("activation_same_owner_reentrancy", testActivationSameOwnerReentrancy),
            ("navigation_function_metadata", testNavigationFunctionMetadata),
            ("navigation_metadata_blocked", testNavigationMetadataBlocked),
            ("navigation_metadata_interruptions", testNavigationMetadataInterruptions),
            ("navigation_metadata_clock", testNavigationMetadataClock),
            ("lifecycle_read_reentrancy", testLifecycleReadReentrancy),
            ("empty_mark_bounds", testEmptyMarkBounds),
            ("explicit_shift_space", testExplicitShiftSpace),
            ("explicit_shift_space_idle", testExplicitShiftSpaceIdle),
            ("explicit_shift_space_japanese_conversion", testExplicitShiftSpaceJapaneseConversion),
            ("local_general_words", testLocalGeneralWords),
            ("local_delayed_capture_intent", testLocalDelayedCaptureIntent),
            ("local_capture_interruptions", testLocalCaptureInterruptions),
            ("local_refusals", testLocalRefusals),
            ("local_delayed_receipt_repeat", testLocalDelayedReceiptAndRepeat),
            ("local_foreign_then_old_receipt", testLocalForeignThenOldReceipt),
            ("local_receipt_ordinary_input", testLocalReceiptOrdinaryInput),
            ("local_final_string_external_mark", testLocalFinalStringExternalMark),
            ("local_delimiter_continuation", testLocalDelimiterContinuation),
            ("leading_marker_retirement", testLeadingMarkerRetirement),
            ("local_delimiter_stale_snapshot", testLocalDelimiterStaleSnapshot),
            ("ax_delimiter_stale_native", testAXDelimiterStaleNative),
            ("ax_navigation_stale_native", testAXNavigationStaleNative),
            ("ax_bound_held_cycle", testAXBoundHeldCycle),
            ("ax_delimiter_variants", testAXDelimiterVariants),
            ("ax_comma_ordinary_continuation", testAXCommaContinuesOrdinary),
            ("escape_to_app_ax_consecutive", testEscapeToAppAXConsecutiveEsc),
            ("ax_bound_refusals", testAXBoundRefusals),
            ("ax_binding_refusals", testAXBindingRefusals),
            ("ax_ack_learning", testAXAckLearning),
            ("ax_ack_refusals", testAXAckRefusals),
            ("ax_unbound_older_history", testAXUnboundOlderHistory),
            ("ax_expiry_second_backspace", testAXExpiryAndSecondBackspace),
            ("ax_reentrancy", testAXReentrancy),
            ("local_delimiter_refusals", testLocalDelimiterRefusals),
            ("local_delimiter_interruptions", testLocalDelimiterInterruptions),
            ("local_delimiter_second_backspace", testLocalDelimiterSecondBackspace),
            ("explicit_no_document_access", testExplicitNoDocumentAccess),
            ("delimiter_idle_commit", testDelimiterIdleCommit),
            ("delimiter_refused_old_echo", testDelimiterRefusedOldEcho),
            ("delimiter_foreign_surrogate", testDelimiterForeignSurrogate),
            ("segment_nested_receipt", testSegmentNestedReceipt)
        ]
        let filter = environment["TACIT_TEST_FILTER"]
        precondition(filter == nil || cases.contains { $0.0 == filter }, "unknown TACIT_TEST_FILTER")
        for (name, test) in cases where filter == nil || filter == name {
            FileHandle.standardError.write(Data("Controller test: \(name)\n".utf8))
            test()
        }
        print("Controller tests passed.")
    }

    private static func testHeldShiftRightDown() {
        let (client, controller, start) = historicalFixture(textView: true)
        let t = gestureTime; gestureTime += 20
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        client.resetReadCounts()
        _ = flags(56, sides: 0, time: t, controller, client, aggregate: true)
        precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks)
        precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0)
        _ = flags(60, sides: 0, time: t + 0.350, controller, client, aggregate: true)
        expectMark(client, at: start, text: "dkssud", "right DOWN after held left must cycle before either release")
        precondition(client.documentText == "앞😀 dkssud hello " && client.insertTextCallCount == inserts)
        _ = flags(60, sides: 0, time: t + 1.350, controller, client, aggregate: true)
        precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
        _ = flags(60, sides: 0, time: t + 1.400, controller, client, aggregate: true)
        expectMark(client, at: start, text: "안녕", "fresh right DOWN under same left hold cycles again")
        _ = flags(60, sides: 0, time: t + 1.450, controller, client, aggregate: true)
        _ = flags(56, sides: 0, time: t + 4.000, controller, client)
        expectMark(client, at: start, text: "안녕", "left UP leaves mark unconfirmed")
        precondition(client.setMarkedTextCallCount == marks + 2 && client.insertTextCallCount == inserts)
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
    }

    private static func testHeldShiftThresholdAndEarlyRight() {
        for early in [false, true] {
            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 10
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            if early {
                _ = flags(60, sides: 0, time: time + 0.050, controller, client, aggregate: true)
                _ = flags(60, sides: 0, time: time + 0.100, controller, client, aggregate: true)
            }
            _ = flags(60, sides: 0, time: time + 0.299, controller, client, aggregate: true)
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
            precondition(client.documentText == "앞😀 안녕 hello ", "299ms is strictly too early")
            expectNoGestureReads(client, "no reads for early presses or releases")
            _ = flags(60, sides: 0, time: time + 0.2995, controller, client, aggregate: true)
            expectNoGestureReads(client, "early right UP preserves the left candidate without reads")
            _ = flags(60, sides: 0, time: time + 0.300, controller, client, aggregate: true)
            expectMark(client, at: start, text: "dkssud", "exactly 300ms must cycle, without rounding tolerance")
            precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
            client.resetReadCounts()
            _ = flags(60, sides: 0, time: time + 1, controller, client, aggregate: true)
            _ = flags(56, sides: 0, time: time + 2, controller, client)
            expectNoGestureReads(client, "releases do not inspect the document")
            expectMark(client, at: start, text: "dkssud", "releases leave explicit settlement pending")
        }
        // A first right press at the boundary is independently positive, not just
        // a trace that happened to contain several earlier right transitions.
        let (client, controller, start) = historicalFixture(textView: true)
        heldShift(controller, client)
        expectMark(client, at: start, text: "dkssud", "fresh first right DOWN at 300ms")
    }

    private static func testHeldShiftLongHolds() {
        for early in [false, true] {
            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 100
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            if early {
                _ = flags(60, sides: 0, time: time + 0.050, controller, client, aggregate: true)
                // No events/timer callbacks occur as the early right remains held.
                precondition(client.documentText == "앞😀 안녕 hello ")
                _ = flags(60, sides: 0, time: time + 10, controller, client, aggregate: true)
            }
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
            expectNoGestureReads(client, "long left/early right hold and release cannot read or fire")
            _ = flags(60, sides: 0, time: time + 20, controller, client, aggregate: true)
            expectMark(client, at: start, text: "dkssud", "no maximum duration for a valid left hold")
            client.resetReadCounts()
            _ = flags(60, sides: 0, time: time + 40, controller, client, aggregate: true)
            precondition(client.setMarkedTextCallCount == marks + 1, "long right UP cannot repeat the cycle")
            expectNoGestureReads(client, "long right release is read-free")
            _ = flags(60, sides: 0, time: time + 50, controller, client, aggregate: true)
            expectMark(client, at: start, text: "안녕", "fresh right press still cycles during the same long left hold")
            _ = flags(56, sides: 0, time: time + 60, controller, client, aggregate: true)
            client.resetReadCounts()
            _ = flags(60, sides: 0, time: time + 70, controller, client)
            expectNoGestureReads(client, "left-first release and final right release never settle")
            expectMark(client, at: start, text: "안녕", "either release order leaves the mark pending")
            precondition(client.setMarkedTextCallCount == marks + 2 && client.insertTextCallCount == inserts)
        }
    }

    private static func testHeldShiftInvalidReady() {
        typealias Step = (UInt16, TimeInterval, NSEvent.ModifierFlags, Bool)
        var interruptions: [(String, [Step])] = [
            ("duplicate left", [(56, 0.1, [], true)]),
            ("unknown shifted code", [(59, 0.1, [], true)]),
            ("right-first", [(56, 0.1, [], true)]),
            ("replayed left", [(56, 0, [], true)])
        ]
        for invalid in [-1.0, Double.nan, Double.infinity, -Double.infinity] {
            interruptions.append(("invalid clock \(invalid)", [(60, invalid, [], true)]))
        }
        for modifier: NSEvent.ModifierFlags in [.control, .option, .command, .function, .capsLock, .numericPad, .help] {
            interruptions.append(("other modifier \(modifier.rawValue)", [(59, 0.1, modifier, true), (59, 0.2, [], true)]))
        }
        for (name, steps) in interruptions {
            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 10
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            _ = flags(name == "right-first" ? 60 : 56, sides: 0, time: time, controller, client, aggregate: true)
            for (code, offset, extra, shifted) in steps {
                let stamp = offset.isFinite && offset >= 0 ? time + offset : offset
                _ = flags(code, sides: 0, time: stamp, controller, client, extra: extra, aggregate: shifted)
            }
            for offset in [0.4, 0.5, 0.6] {
                _ = flags(60, sides: 0, time: time + offset, controller, client, aggregate: true)
            }
            precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, name)
            expectNoGestureReads(client, "interrupted readiness must stay blocked: \(name)")
            _ = flags(56, sides: 0, time: time + 0.7, controller, client)
            heldShift(controller, client, time: time + 1)
            expectMark(client, at: start, text: "dkssud", "real all-up rearms after \(name)")
        }
    }

    private static func testHeldShiftCallbackReset() {
        for callback in ["release", "commit", "all-up-key"] {
            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 10
            let inserts = client.insertTextCallCount
            var calls = 0
            client.setMarkedTextCallback {
                calls += 1
                switch callback {
                case "commit": controller.commitComposition(client)
                case "all-up-key":
                    precondition(press("", keyCode: 124, controller: controller, client: client, timestamp: time + 0.310))
                default:
                    _ = flags(60, sides: 0, time: time + 0.310, controller, client, aggregate: true)
                    _ = flags(56, sides: 0, time: time + 0.320, controller, client)
                }
            }
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 0.300, controller, client, aggregate: true)
            client.setMarkedTextCallback(nil)
            precondition(calls == 1 && client.documentText == "앞😀 dkssud hello ")
            precondition(client.insertTextCallCount == inserts + (callback == "commit" ? 1 : 0))
            if callback == "commit" { precondition(RecentRange.isAbsentMark(client.nativeMarkedRange)) }
            else { expectMark(client, at: start, text: "dkssud", "reentrant releases preserve the acknowledged mark") }
            let marks = client.setMarkedTextCallCount
            client.resetReadCounts()
            _ = flags(60, sides: 0, time: time + 0.4, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 0.5, controller, client, aggregate: true)
            precondition(client.setMarkedTextCallCount == marks, "callback \(callback) cannot retain readiness")
            expectNoGestureReads(client, "applying-suppressed all-up cannot establish a baseline")
            _ = flags(56, sides: 0, time: time + 0.6, controller, client)
            if callback != "commit" {
                heldShift(controller, client, time: time + 1)
                expectMark(client, at: start, text: "안녕", "fresh observed all-up permits a new hold after callback")
            }
        }
    }

    private static func testHeldShiftFailedOwnership() {
        for failure in ["preflight", "postflight"] {
            let (client, controller, _) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 10
            if failure == "preflight" { client.setWrongActualRange(true) }
            else { client.setIgnoreRangedMarkedText(true) }
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 0.300, controller, client, aggregate: true)
            client.setWrongActualRange(false); client.setIgnoreRangedMarkedText(false)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            _ = flags(60, sides: 0, time: time + 0.4, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 0.5, controller, client, aggregate: true)
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "failed \(failure) cancels readiness")
            precondition(client.documentText == "앞😀 안녕 hello ")
            expectNoGestureReads(client, "failed ownership stays blocked until observed all-up")
        }
    }

    private static func testHeldShiftLearning() {
        let home = ProcessInfo.processInfo.environment["TACIT_TEST_HOME"]!
        let path = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/tacit/lexicon.json")
        func evidence() -> NSDictionary? {
            guard FileManager.default.fileExists(atPath: path.path) else { return nil }
            return try! JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? NSDictionary
        }
        for (taps, confirm) in [(1, false), (2, true), (17, false), (17, true)] {
            let (client, controller, start) = historicalFixture(textView: true)
            let before = evidence()
            let time = gestureTime; gestureTime += 30
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            for index in 0..<taps {
                let down = time + 0.300 + Double(index)
                _ = flags(60, sides: 0, time: down, controller, client, aggregate: true)
                expectMark(client, at: start, text: index % 2 == 0 ? "dkssud" : "안녕", "learning trace must really cycle each right DOWN")
                precondition(evidence() == before, "opening/intermediate cycles never record correction evidence")
                _ = flags(60, sides: 0, time: down + 0.1, controller, client, aggregate: true)
            }
            _ = flags(56, sides: 0, time: time + Double(taps) + 1, controller, client)
            precondition(evidence() == before, "left release never confirms or learns")
            precondition(press(confirm ? "\r" : "\u{1b}", keyCode: confirm ? 36 : 53, controller: controller, client: client))
            let settled = evidence()
            if confirm && taps % 2 != 0 {
                precondition((settled?["once"] as? [String: String])?["dkssud"] == "english", "many cycles plus one explicit correction count only once")
                precondition((settled?["learned"] as? [String: String])?["dkssud"] == nil, "one correction cannot promote by cycling")
            } else {
                precondition(settled == before, "cancel and full-loop confirmation never learn")
            }
            controller.commitComposition(client)
            controller.commitComposition(client)
            precondition(evidence() == settled, "repeated settlement callbacks cannot duplicate once/shapes evidence")
            precondition(client.documentText == (confirm && taps % 2 != 0 ? "앞😀 dkssud hello " : "앞😀 안녕 hello "))
        }
    }

    private static func testHeldShiftNormalizedTrace() {
        let (client, controller, start) = historicalFixture(textView: true)
        // Exact IMK entry observations, not reconstructed host/device-dependent masks.
        let trace: [(UInt16, UInt, TimeInterval)] = [
            (56, 131072, 235111.6469332917),
            (60, 131072, 235111.68016412502),
            (56, 131072, 235111.7143984167),
            (60, 0, 235111.74960425)
        ]
        precondition(!flags(60, sides: 0, time: 235110.64443491667, controller, client))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        client.resetReadCounts()
        for step in trace {
            precondition(!flags(step.0, sides: 0, time: step.2, controller, client, aggregate: step.1 != 0))
            precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
            precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0)
        }
        // This recorded old simultaneous gesture is intentionally no longer positive.
        for step in trace { precondition(!flags(step.0, sides: 0, time: step.2, controller, client, aggregate: step.1 != 0)) }
        precondition(client.setMarkedTextCallCount == marks, "old normalized trace cannot replay or cycle")
        _ = flags(60, sides: 0, time: 235112, controller, client)
        heldShift(controller, client, time: 235113)
        expectMark(client, at: start, text: "dkssud", "normalized held-left stream opens the owned word")
        precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
        precondition(client.documentText == "앞😀 dkssud hello ")
        expectRange(client.nativeSelection, NSRange(location: 10, length: 0), "normalized trace exact UTF16 caret and suffix")
    }

    private static func testHeldShiftNormalizedOrders() {
        for stripped in [false, true] {
            for first: UInt16 in [56, 60] {
                for release: UInt16 in [56, 60] {
                    let (client, controller, start) = historicalFixture(textView: true)
                    let time = gestureTime; gestureTime += 2
                    let second: UInt16 = first == 56 ? 60 : 56
                    let last: UInt16 = release == 56 ? 60 : 56
                    let marks = client.setMarkedTextCallCount
                    // Both source metadata variants normalize to real IMK aggregate flags.
                    let masks: [UInt] = stripped ? [0, 0, 0, 0] : [first == 56 ? 2 : 4, 6, release == 56 ? 4 : 2, 0]
                    _ = flags(first, sides: masks[0], time: time, controller, client, aggregate: true)
                    _ = flags(second, sides: masks[1], time: time + 0.300, controller, client, aggregate: true)
                    if first == 56 {
                        expectMark(client, at: start, text: "dkssud", "left-first cycles on right DOWN for either release order")
                    }
                    _ = flags(release, sides: masks[2], time: time + 1.300, controller, client, aggregate: true)
                    _ = flags(last, sides: masks[3], time: time + 1.500, controller, client, aggregate: false)
                    if first == 56 {
                        expectMark(client, at: start, text: "dkssud", "neither release settles or cycles the mark")
                    } else {
                        precondition(client.documentText == "앞😀 안녕 hello ", "right-first is not a candidate")
                    }
                    precondition(client.setMarkedTextCallCount == marks + (first == 56 ? 1 : 0))
                }
            }
        }
        // Former rawbit-only 'invalid' cases normalize identically on the IMK path.
        for masks: [UInt] in [[0, 6, 4, 0], [6, 6, 4, 0], [2, 0, 4, 0], [2, 6, 0, 0]] {
            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 2
            for (index, code) in [UInt16(56), 60, 56, 60].enumerated() {
                _ = flags(code, sides: masks[index], time: time + Double(index) * 0.300, controller, client, aggregate: index != 3)
            }
            expectMark(client, at: start, text: "dkssud", "device bits cannot change canonical event grammar")
        }
    }

    private static func testHeldShiftMouseSettlement() {
        // Real AppKit click evidence: committing the trailing composition arrives
        // after the final unmodified key and before the native caret relocation.
        // No navigation key or fabricated all-up may prime the first gesture.
        for suffix in ["composing", "space", "enter"] {
            let client = RecordingClient(textViewText: "")
            client.setConformingRangeReadEchoes(true)
            let controller = makeController(client)
            controller.activateServer(client)
            for key in "dkssud" {
                precondition(press(String(key), keyCode: 0, controller: controller, client: client))
            }
            precondition(!press(" ", keyCode: 49, controller: controller, client: client))
            client.typeText(" ")
            for key in "apfhd" {
                precondition(press(String(key), keyCode: 0, controller: controller, client: client))
            }
            if suffix == "space" {
                precondition(!press(" ", keyCode: 49, controller: controller, client: client))
                client.typeText(" ")
            } else if suffix == "enter" {
                precondition(press("\r", keyCode: 36, controller: controller, client: client))
            }
            controller.commitComposition(client)
            controller.commitComposition(client) // A redundant idle settlement adds no evidence.
            let original = suffix == "space" ? "안녕 메롱 " : "안녕 메롱"
            precondition(client.documentText == original)
            client.setSelection(NSRange(location: 1, length: 0))
            let time = gestureTime; gestureTime += 2
            let inserts = client.insertTextCallCount
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            precondition(client.documentText == original)
            _ = flags(60, sides: 0, time: time + 0.350, controller, client, aggregate: true)
            expectMark(client, at: 0, text: "dkssud", "first right DOWN after same-owner idle settlement: \(suffix)")
            precondition(client.documentText == "dkssud" + original.dropFirst(2))
            precondition(client.insertTextCallCount == inserts)
            _ = flags(60, sides: 0, time: time + 0.4, controller, client, aggregate: true)
            _ = flags(56, sides: 0, time: time + 0.5, controller, client)
            expectMark(client, at: 0, text: "dkssud", "left UP must leave historical mark open")
            precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
            precondition(client.documentText == original)
        }
    }

    private static func testDelayedBoundaryMouseSameWord() {
        let home = ProcessInfo.processInfo.environment["TACIT_TEST_HOME"]!
        let lexicon = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/tacit/lexicon.json")
        func evidence() -> Data? { try? Data(contentsOf: lexicon) }
        func fixture(_ words: Int) -> (RecordingClient, TestTacitController) {
            let client = RecordingClient(textViewText: "")
            let controller = makeController(client)
            controller.activateServer(client)
            for _ in 0..<words {
                for key in "dkssud" {
                    precondition(press(String(key), keyCode: 0, controller: controller, client: client))
                }
                precondition(!press(" ", keyCode: 49, controller: controller, client: client))
                client.typeText(" ")
            }
            precondition(client.documentText == String(repeating: "안녕 ", count: words))
            return (client, controller)
        }

        // setSelection models host-side mouse relocation in a disposable NSTextView;
        // it is not evidence of an actual mouse event or an installed input method.
        // No key, all-up event, or settlement observes the final Space first.
        for (words, start, location) in [(1, 0, 1), (1, 0, 2), (2, 3, 4), (2, 3, 5), (2, 0, 1)] {
            let (client, controller) = fixture(words)
            let original = client.documentText
            let before = evidence()
            client.setSelection(NSRange(location: location, length: 0))
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            let time = gestureTime; gestureTime += 5
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            for index in 0..<3 {
                let down = time + 0.500 + Double(index)
                _ = flags(60, sides: 0, time: down, controller, client, aggregate: true)
                let word = index % 2 == 0 ? "dkssud" : "안녕"
                let expected = (original as NSString).replacingCharacters(in: NSRange(location: start, length: 2), with: word)
                precondition(client.documentText == expected, "delayed boundary must cycle only the selected word and preserve its suffix")
                expectRange(client.nativeMarkedRange, NSRange(location: start, length: word.utf16.count), "delayed boundary exact native mark")
                expectMark(client, at: start, text: word, "delayed boundary right DOWN")
                expectRange(client.nativeSelection, NSRange(location: start + word.utf16.count, length: 0), "delayed boundary caret before retained Space")
                precondition(client.setMarkedTextCallCount == marks + UInt(index) + 1 && client.insertTextCallCount == inserts)
                precondition(evidence() == before, "opening and cycling must not learn")
                _ = flags(60, sides: 0, time: down + 0.1, controller, client, aggregate: true)
            }
            _ = flags(56, sides: 0, time: time + 4, controller, client)
            precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
            precondition(client.documentText == original && RecentRange.isAbsentMark(client.nativeMarkedRange), "cancel restores the original word and suffix")
            precondition(evidence() == before, "cancel must not learn")
        }

        for anomaly in ["changed word", "changed boundary", "foreign mark", "selection"] {
            let (client, controller) = fixture(1)
            switch anomaly {
            case "changed word":
                client.setSelection(NSRange(location: 0, length: 1)); client.typeText("나")
                client.setSelection(NSRange(location: 1, length: 0))
            case "changed boundary":
                client.setSelection(NSRange(location: 2, length: 1)); client.typeText("!")
                client.setSelection(NSRange(location: 1, length: 0))
            case "foreign mark":
                client.setMarkedText(NSAttributedString(string: "안녕"), selectionRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 2))
            default:
                client.setSelection(NSRange(location: 0, length: 1))
            }
            let text = client.documentText, selection = client.nativeSelection, mark = client.nativeMarkedRange
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount, before = evidence()
            let time = gestureTime; gestureTime += 2
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 0.500, controller, client, aggregate: true)
            precondition(client.documentText == text && client.nativeSelection == selection && client.nativeMarkedRange == mark, "\(anomaly) must preserve native text, selection and mark")
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts && evidence() == before, "\(anomaly) must not edit or learn")
        }
    }

    private static func testHeldShiftSettlementInterruptions() {
        for phase in ["left", "early-right", "fired-right", "right-up"] {
            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 3
            _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
            if phase != "left" {
                _ = flags(60, sides: 0, time: time + (phase == "early-right" ? 0.05 : 0.35), controller, client, aggregate: true)
            }
            if phase == "right-up" {
                _ = flags(60, sides: 0, time: time + 0.4, controller, client, aggregate: true)
            }
            controller.commitComposition(client)
            controller.commitComposition(client)
            client.setSelection(NSRange(location: start + 1, length: 0))
            let original = client.documentText
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            _ = flags(60, sides: 0, time: time + 0.6, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 0.7, controller, client, aggregate: true)
            precondition(client.documentText == original && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "settlement must interrupt active phase \(phase)")
            precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0)
        }
        let client = RecordingClient(textViewText: "")
        let controller = makeController(client)
        controller.activateServer(client)
        controller.commitComposition(client)
        controller.commitComposition(client)
        client.resetReadCounts()
        heldShift(controller, client)
        precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0, "settlement cannot invent an initial all-up baseline")
        precondition(client.setMarkedTextCallCount == 0 && client.insertTextCallCount == 0)
    }

    private static func testHeldShiftKnownUp() {
        for interruption in ["stale-key", "stale-flags"] {
            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 10
            controller.commitComposition(client)
            let marks = client.setMarkedTextCallCount
            if interruption == "stale-key" {
                _ = press("", keyCode: 124, controller: controller, client: client, timestamp: -1)
            } else if interruption == "stale-flags" {
                _ = flags(60, sides: 0, time: -1, controller, client)
            }
            controller.commitComposition(client) // Settlement cannot rearm an uncertain baseline.
            heldShift(controller, client, time: time)
            precondition(client.setMarkedTextCallCount == marks, "no baseline after \(interruption): full hold must not fire")
            // The final up just observed rearms. A later exact normalized hold works.
            _ = flags(59, sides: 0, time: time + 0.5, controller, client)
            heldShift(controller, client, time: time + 1)
            expectMark(client, at: start, text: "dkssud", "actual nonShift all-up baseline permits canonical hold")
        }
        // Reactivating while Shift is held cannot invent the missing initial all-up.
        let client = RecordingClient(textViewText: "")
        let controller = makeController(client)
        controller.activateServer(client)
        let time = gestureTime; gestureTime += 10
        _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
        controller.activateServer(client)
        _ = flags(60, sides: 0, time: time + 0.03, controller, client, aggregate: true)
        _ = flags(56, sides: 0, time: time + 0.06, controller, client, aggregate: true)
        _ = flags(60, sides: 0, time: time + 0.09, controller, client, aggregate: false)
        precondition(client.documentText.isEmpty && client.setMarkedTextCallCount == 0 && client.insertTextCallCount == 0)
        // A stale all-up cannot rewind the watermark or rearm after cancellation.
        _ = press("d", keyCode: 2, controller: controller, client: client, modifiers: .shift, timestamp: time + 1)
        let marks = client.setMarkedTextCallCount
        _ = flags(60, sides: 0, time: time + 0.5, controller, client)
        heldShift(controller, client, time: time + 2)
        precondition(client.setMarkedTextCallCount == marks)
        _ = flags(60, sides: 0, time: time + 3, controller, client)
        heldShift(controller, client, time: time + 4)
        precondition(client.setMarkedTextCallCount == marks + 1)
    }

    private static func testHeldShiftOrders() {
        for taps in [1, 3, 17] {
            for confirm in [false, true] {
                let (client, controller, start) = historicalFixture(textView: true)
                let selected = client.nativeSelection
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                let mask = controller.recognizedEvents(client)
                precondition(mask & Int(NSEvent.EventTypeMask.flagsChanged.rawValue) != 0)
                precondition(mask & Int(NSEvent.EventTypeMask.keyDown.rawValue) != 0)
                let time = gestureTime; gestureTime += 30
                client.resetReadCounts()
                precondition(!flags(56, sides: 0, time: time, controller, client, aggregate: true))
                precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks)
                expectRange(client.nativeSelection, selected, "left alone preserves selection")
                expectNoGestureReads(client, "holding left never queries the document")
                for index in 0..<taps {
                    // One left DOWN for the entire sequence, even beyond 500ms.
                    let down = time + 3 + Double(index)
                    precondition(!flags(60, sides: 0, time: down, controller, client, aggregate: true))
                    let text = index % 2 == 0 ? "dkssud" : "안녕"
                    expectMark(client, at: start, text: text, "each right DOWN cycles before either release")
                    expectRange(client.nativeSelection, NSRange(location: start + text.utf16.count, length: 0), "exact UTF16 caret before suffix")
                    precondition(client.documentText == "앞😀 " + text + " hello ")
                    precondition(client.setMarkedTextCallCount == marks + UInt(index) + 1 && client.insertTextCallCount == inserts)
                    client.resetReadCounts()
                    precondition(!flags(60, sides: 0, time: down + 0.9, controller, client, aggregate: true))
                    expectNoGestureReads(client, "right UP neither reads nor cycles")
                    precondition(client.setMarkedTextCallCount == marks + UInt(index) + 1)
                }
                let last = time + 3 + Double(taps)
                precondition(!flags(56, sides: 0, time: last, controller, client))
                expectMark(client, at: start, text: "dkssud", "left UP leaves the final odd-tap mark owned")
                expectNoGestureReads(client, "left UP does not read, confirm or cancel")
                precondition(client.insertTextCallCount == inserts)
                // Replay and duplicate release invalidate, never cycle the final mark.
                precondition(!flags(56, sides: 0, time: last, controller, client))
                heldShift(controller, client, time: time)
                precondition(client.setMarkedTextCallCount == marks + UInt(taps))
                precondition(press(confirm ? "\r" : "\u{1b}", keyCode: confirm ? 36 : 53, controller: controller, client: client))
                precondition(client.documentText == (confirm ? "앞😀 dkssud hello " : "앞😀 안녕 hello "))
                precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
                precondition(client.insertTextCallCount == inserts + 1, "explicit settlement inserts exactly once")
            }
        }
    }

    private static func testBackspaceOwnedSpaceFirstGesture() {
        for (prefix, suffix) in [("", ""), ("앞😀 ", " hello")] {
            let client = RecordingClient(textViewText: prefix + suffix)
            let controller = makeController(client)
            controller.activateServer(client)
            let start = prefix.utf16.count
            client.setSelection(NSRange(location: start, length: 0))
            for key in "dkssud" {
                precondition(press(String(key), keyCode: 0, controller: controller, client: client))
            }
            expectMark(client, at: start, text: "안녕", "ordinary typing before Space")
            precondition(!press(" ", keyCode: 49, controller: controller, client: client))
            client.typeText(" ")
            precondition(client.documentText == prefix + "안녕 " + suffix)
            expectRange(client.nativeSelection, NSRange(location: start + 3, length: 0), "host inserted Space")
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client), "Backspace must pass to the host")
            // Model the host's deletion of just the preceding Space, not an IMK edit.
            client.setSelection(NSRange(location: start + 2, length: 1))
            client.typeText("")
            precondition(client.documentText == prefix + "안녕" + suffix)
            expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "host deleted only Space")
            precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))

            // The Backspace keydown itself established the baseline; no intervening
            // arrow, all-up, or other priming event may precede this first gesture.
            let t = gestureTime; gestureTime += 2
            precondition(!flags(56, sides: 0, time: t, controller, client, aggregate: true))
            precondition(!flags(60, sides: 0, time: t + 0.350, controller, client, aggregate: true))
            expectMark(client, at: start, text: "dkssud", "first right DOWN after deleting Space reopens the word")
            precondition(client.documentText == prefix + "dkssud" + suffix)
            expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "reopened roman caret")
            precondition(!flags(60, sides: 0, time: t + 0.400, controller, client, aggregate: true))
            precondition(!flags(60, sides: 0, time: t + 0.450, controller, client, aggregate: true))
            expectMark(client, at: start, text: "안녕", "fresh right DOWN cycles back")
            precondition(client.documentText == prefix + "안녕" + suffix)
            expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "cycled Korean caret")
            precondition(!flags(60, sides: 0, time: t + 0.500, controller, client, aggregate: true))
            precondition(!flags(56, sides: 0, time: t + 0.550, controller, client))
        }
    }

    private static func testOwnedEditRecomposition() {
        // The first case is deliberately the minimal two-space regression: both
        // deletes are host edits and the first gesture follows immediately.
        for (prefix, suffix, separators, earlierWord) in [
            ("", "", "  ", false),
            ("앞😀 ", " 뒤😀", "  ", false),
            ("앞😀 ", " 뒤😀", " \n ", false),
            ("앞😀 ", " 뒤😀", " \n", true)
        ] {
            let client = RecordingClient(textViewText: prefix + suffix)
            let controller = makeController(client)
            controller.activateServer(client)
            let start = prefix.utf16.count
            client.setSelection(NSRange(location: start, length: 0))
            for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
            expectMark(client, at: start, text: "안녕", "owned word before separators")
            for separator in separators {
                if separator == " " {
                    precondition(!press(" ", keyCode: 49, controller: controller, client: client))
                    client.typeText(" ")
                } else {
                    precondition(!press("\r", keyCode: 36, controller: controller, client: client), "idle Enter belongs to the host")
                    client.typeText("\n")
                }
            }
            if earlierWord {
                precondition(!press(".", keyCode: 47, controller: controller, client: client))
                client.typeText(".")
                for key in "hello" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
                precondition(!press(" ", keyCode: 49, controller: controller, client: client))
                client.typeText(" ")
                client.setSelection(NSRange(location: start + 2 + separators.utf16.count, length: 0))
            }
            let later = earlierWord ? ".hello " : ""
            precondition(client.documentText == prefix + "안녕" + separators + later + suffix)
            for _ in separators {
                precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client), "Backspace belongs to the host")
                hostBackspace(client)
            }
            precondition(client.documentText == prefix + "안녕" + later + suffix)
            expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "host removed all separators")
            precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
            heldShift(controller, client)
            expectRange(client.nativeMarkedRange, NSRange(location: start, length: 6), "recomposition exact native mark")
            expectMark(client, at: start, text: "dkssud", "first gesture after host deletes reopens owned word")
            precondition(client.documentText == prefix + "dkssud" + later + suffix)
            expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "recomposition caret")
        }

        // Determine the surviving prefix from actual composition renderings, not
        // from UTF-16 length or a presumed one-key-per-character mapping.
        var matchingPrefixes: [String] = []
        for count in 1..<"dkssud".count {
            let keys = String("dkssud".prefix(count))
            let client = RecordingClient(textViewText: "")
            let controller = makeController(client)
            controller.activateServer(client)
            for key in keys { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
            let first = client.documentText
            heldShift(controller, client)
            if first == "안" || client.documentText == "안" { matchingPrefixes.append(keys) }
        }
        precondition(matchingPrefixes == ["dks"], "the visible remainder must have exactly one original key prefix: \(matchingPrefixes)")
        let prefix = "앞😀 ", suffix = " 뒤😀"
        let client = RecordingClient(textViewText: prefix + suffix)
        let controller = makeController(client)
        controller.activateServer(client)
        let start = prefix.utf16.count
        client.setSelection(NSRange(location: start, length: 0))
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        precondition(press("\r", keyCode: 36, controller: controller, client: client), "Enter confirms the composition without a host newline")
        precondition(client.documentText == prefix + "안녕" + suffix)
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
        hostBackspace(client)
        precondition(client.documentText == prefix + "안" + suffix)
        expectRange(client.nativeSelection, NSRange(location: start + 1, length: 0), "host removed the final Korean character")
        heldShift(controller, client)
        expectRange(client.nativeMarkedRange, NSRange(location: start, length: 3), "surviving prefix exact native mark")
        expectMark(client, at: start, text: "dks", "first gesture reopens the unique rendered prefix")
        precondition(client.documentText == prefix + "dks" + suffix)
        expectRange(client.nativeSelection, NSRange(location: start + 3, length: 0), "surviving prefix caret")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client), "cancel restores the edited word")
        precondition(client.documentText == prefix + "안" + suffix && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 1, length: 0), "cancel restores edited-word caret")
        heldShift(controller, client)
        expectRange(client.nativeMarkedRange, NSRange(location: start, length: 3), "retry exact native mark")
        expectMark(client, at: start, text: "dks", "cancelled edited word can be reopened")
        precondition(client.documentText == prefix + "dks" + suffix)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == prefix + "안" + suffix && RecentRange.isAbsentMark(client.nativeMarkedRange))
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
        hostBackspace(client)
        precondition(client.documentText == prefix + suffix)
        expectDeleteGestureDoesNotEdit(client, controller, "deleting the remaining word leaves no target")
    }

    // The host receives the original key; these helpers model its actual selected
    // range and replacement, rather than asking the input method to delete text.
    private static func nativeDeleteFixture(_ boundary: Bool = true) -> (RecordingClient, TestTacitController, Int) {
        let prefix = "앞😀 ", suffix = " hello"
        let client = RecordingClient(textViewText: prefix + suffix)
        let controller = makeController(client)
        controller.activateServer(client)
        let start = prefix.utf16.count
        client.setSelection(NSRange(location: start, length: 0))
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        if boundary {
            precondition(!press(" ", keyCode: 49, controller: controller, client: client))
            client.typeText(" ")
        } else {
            precondition(press("\r", keyCode: 36, controller: controller, client: client))
        }
        return (client, controller, start)
    }

    private static func hostBackspace(_ client: RecordingClient) {
        let selection = client.nativeSelection
        if selection.length == 0 {
            precondition(selection.location > 0)
            client.setSelection(NSRange(location: selection.location - 1, length: 1))
        }
        client.typeText("")
    }

    private static func expectDeleteGestureDoesNotEdit(_ client: RecordingClient, _ controller: TestTacitController, _ reason: String) {
        let text = client.documentText, selection = client.nativeSelection, mark = client.nativeMarkedRange
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        heldShift(controller, client)
        // Modifier shortcuts and interrupted reads can block the first gesture's
        // baseline. Rearm using a real all-up flags event, then try again so the
        // assertion also checks that stale history was invalidated.
        let time = gestureTime; gestureTime += 1
        precondition(!flags(56, sides: 0, time: time, controller, client))
        heldShift(controller, client)
        precondition(client.documentText == text && client.nativeSelection == selection && client.nativeMarkedRange == mark, "\(reason): gesture must preserve native state")
        precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "\(reason): gesture must not issue an edit")
    }

    private static func testNativeDeleteNegativeKeys() {
        do {
            let (client, controller, start) = nativeDeleteFixture(false)
            expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "Enter leaves caret after word")
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            client.typeText("나")
            precondition(client.documentText == "앞😀 안나 hello")
            expectDeleteGestureDoesNotEdit(client, controller, "changed word after host Backspace")
        }
        do {
            let (client, controller, start) = nativeDeleteFixture()
            client.setSelection(NSRange(location: start + 2, length: 1))
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            precondition(client.documentText == "앞😀 안녕 hello")
            expectDeleteGestureDoesNotEdit(client, controller, "selected delimiter deletion")
        }
        let shortcuts: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("forward delete", 117, []), ("Fn backspace", 51, .function),
            ("Option backspace", 51, .option), ("Command backspace", 51, .command)
        ]
        for (name, code, modifiers) in shortcuts {
            let (client, controller, start) = nativeDeleteFixture()
            precondition(!press("\u{7f}", keyCode: code, controller: controller, client: client, modifiers: modifiers), name)
            // Model the host effect explicitly, including the forward-delete direction.
            if code == 117 { client.setSelection(NSRange(location: start + 3, length: 1)); client.typeText("") }
            else if modifiers == .function { client.setSelection(NSRange(location: start + 3, length: 1)); client.typeText("") }
            else { client.setSelection(NSRange(location: start, length: 3)); client.typeText("") }
            expectDeleteGestureDoesNotEdit(client, controller, name)
        }
    }

    private static func testNativeDeleteUnownedSpaces() {
        let (client, controller, _) = nativeDeleteFixture()
        precondition(!press(" ", keyCode: 49, controller: controller, client: client))
        client.typeText(" ")
        precondition(client.documentText == "앞😀 안녕   hello")
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
        hostBackspace(client)
        precondition(client.documentText == "앞😀 안녕  hello")
        expectDeleteGestureDoesNotEdit(client, controller, "one separator remains after host deletion")
    }

    private static func testNativeDeletePostflightFailures() {
        for failure in ["changed text", "foreign mark", "read reentrancy", "secure", "focus"] {
            let (client, controller, start) = nativeDeleteFixture()
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            precondition(client.documentText == "앞😀 안녕 hello")
            let other = RecordingClient(textViewText: "other")
            var fired = false
            switch failure {
            case "changed text":
                client.setSelection(NSRange(location: start, length: 1)); client.typeText("나")
                client.setSelection(NSRange(location: start + 2, length: 0))
            case "foreign mark":
                client.setMarkedText(NSAttributedString(string: "안녕"), selectionRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: start, length: 2))
                expectRange(client.nativeMarkedRange, NSRange(location: start, length: 2), "foreign mark is real")
            default:
                client.setReadCallback {
                    fired = true
                    switch failure {
                    case "read reentrancy":
                        let time = gestureTime; gestureTime += 1
                        precondition(!flags(60, sides: 0, time: time, controller, client, aggregate: true))
                    case "secure": controller.simulatedSecureInputEnabled = true
                    default: controller.activateServer(other)
                    }
                }
            }
            expectDeleteGestureDoesNotEdit(client, controller, "postflight \(failure)")
            if failure != "changed text" && failure != "foreign mark" { precondition(fired, "postflight callback must run: \(failure)") }
            client.setReadCallback(nil)
            controller.simulatedSecureInputEnabled = false
            if failure == "secure" { expectDeleteGestureDoesNotEdit(client, controller, "secure input cleared") }
            precondition(other.documentText == "other" && other.setMarkedTextCallCount == 0 && other.insertTextCallCount == 0)
        }
    }

    private static func testHeldShiftCurrentAndIdle() {
        let client = RecordingClient(textViewText: "앞😀 ")
        let controller = makeController(client)
        controller.activateServer(client)
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        expectMark(client, at: 4, text: "안녕", "ordinary preview")
        let inserts = client.insertTextCallCount
        heldShift(controller, client)
        expectMark(client, at: 4, text: "dkssud", "held-left/right-tap gesture cycles current ordinary composition")
        precondition(client.insertTextCallCount == inserts)
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.documentText == "앞😀 dkssud" && RecentRange.isAbsentMark(client.nativeMarkedRange))
        let enterInserts = client.insertTextCallCount, enterMarks = client.setMarkedTextCallCount
        expectRange(client.nativeSelection, NSRange(location: 10, length: 0), "Enter-confirmed word ends at exact UTF16 caret")
        heldShift(controller, client)
        expectMark(client, at: 4, text: "안녕", "Enter closes adjacent flip but the acknowledged word end remains a historical target")
        precondition(client.documentText == "앞😀 안녕" && client.insertTextCallCount == enterInserts && client.setMarkedTextCallCount == enterMarks + 1)
        expectRange(client.nativeSelection, NSRange(location: 6, length: 0), "Enter end-caret historical gesture preserves exact resulting caret")
        let empty = RecordingClient(textViewText: "preexisting text")
        let idle = makeController(empty)
        idle.activateServer(empty)
        empty.setSelection(NSRange(location: 4, length: 0))
        _ = flags(60, sides: 0, time: gestureTime, idle, empty); gestureTime += 1
        heldShift(idle, empty)
        precondition(empty.documentText == "preexisting text" && empty.setMarkedTextCallCount == 0 && empty.insertTextCallCount == 0, "no target must not edit")
        // The new trigger preserves the existing guarded just-committed-word cycle.
        let (committed, bridge, _) = historicalFixture(textView: true)
        committed.setSelection(NSRange(location: committed.documentText.utf16.count, length: 0))
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: bridge, client: committed)) }
        precondition(!press(" ", keyCode: 49, controller: bridge, client: committed)); committed.typeText(" ")
        let text = committed.documentText, marks = committed.setMarkedTextCallCount, count = committed.insertTextCallCount
        heldShift(bridge, committed)
        precondition(committed.documentText.hasSuffix(" dkssud ") && committed.setMarkedTextCallCount == marks && committed.insertTextCallCount == count + 1, "held-left/right-tap gesture retains the guarded adjacent flip and delimiter without starting a mark")
        heldShift(bridge, committed)
        precondition(committed.documentText == text && committed.setMarkedTextCallCount == marks, "a repeated gesture cycles the adjacent word back without changing its delimiter")
        precondition(press("\u{1b}", keyCode: 53, controller: bridge, client: committed), "plain Esc still retains adjacent flip")
        precondition(committed.documentText.hasSuffix(" dkssud "))
        let adjacent = RecordingClient(textViewText: "앞😀 ")
        let adjacentController = makeController(adjacent)
        adjacentController.activateServer(adjacent)
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: adjacentController, client: adjacent)) }
        precondition(!press(" ", keyCode: 49, controller: adjacentController, client: adjacent)); adjacent.typeText(" ")
        precondition(adjacent.documentText == "앞😀 안녕 ")
        let repeatedInserts = adjacent.insertTextCallCount, repeatedMarks = adjacent.setMarkedTextCallCount
        let t = gestureTime; gestureTime += 10
        adjacent.resetReadCounts()
        _ = flags(56, sides: 0, time: t, adjacentController, adjacent, aggregate: true)
        expectNoGestureReads(adjacent, "adjacent left-only hold does not read")
        expectRange(adjacent.nativeSelection, NSRange(location: 7, length: 0), "left hold preserves adjacent delimiter-end caret")
        for index in 0..<4 {
            let down = t + 0.350 + Double(index)
            _ = flags(60, sides: 0, time: down, adjacentController, adjacent, aggregate: true)
            let expected = "앞😀 " + (index % 2 == 0 ? "dkssud " : "안녕 ")
            let caret = NSRange(location: expected.utf16.count, length: 0)
            precondition(adjacent.documentText == expected && adjacent.setMarkedTextCallCount == repeatedMarks && RecentRange.isAbsentMark(adjacent.nativeMarkedRange), "guarded adjacent Space commit cycles immediately under one held left without inventing a historical mark")
            expectRange(adjacent.nativeSelection, caret, "adjacent right DOWN exact UTF16 caret and delimiter")
            precondition(adjacent.insertTextCallCount == repeatedInserts + UInt(index) + 1)
            adjacent.resetReadCounts()
            _ = flags(60, sides: 0, time: down + 0.2, adjacentController, adjacent, aggregate: true)
            expectNoGestureReads(adjacent, "adjacent right release does not read")
            precondition(adjacent.documentText == expected && adjacent.insertTextCallCount == repeatedInserts + UInt(index) + 1 && adjacent.setMarkedTextCallCount == repeatedMarks && RecentRange.isAbsentMark(adjacent.nativeMarkedRange))
            expectRange(adjacent.nativeSelection, caret, "adjacent right release preserves exact caret")
        }
        _ = flags(56, sides: 0, time: t + 5, adjacentController, adjacent)
        expectNoGestureReads(adjacent, "adjacent left release does not read")
        precondition(adjacent.documentText == "앞😀 안녕 " && adjacent.insertTextCallCount == repeatedInserts + 4 && adjacent.setMarkedTextCallCount == repeatedMarks && RecentRange.isAbsentMark(adjacent.nativeMarkedRange))
        expectRange(adjacent.nativeSelection, NSRange(location: 7, length: 0), "adjacent left release preserves exact delimiter-end caret")
    }

    private static func testHeldShiftInvalid() {
        typealias Step = (UInt16, UInt, TimeInterval, NSEvent.ModifierFlags, Bool?)
        let base: [Step] = [(56, 2, 0, [], nil), (60, 6, 0.05, [], nil), (56, 4, 0.1, [], nil), (60, 0, 0.15, [], nil)]
        var scenarios: [(String, [Step])] = [
            ("lone left", [(56, 2, 0, [], nil), (56, 0, 0.1, [], nil)]),
            ("lone right", [(60, 4, 0, [], nil), (60, 0, 0.1, [], nil)]),
            ("nonoverlapping", [(56, 2, 0, [], nil), (56, 0, 0.03, [], nil), (60, 4, 0.05, [], nil), (60, 0, 0.1, [], nil)]),
            ("early right at 201ms", [(56, 2, 0, [], nil), (60, 6, 0.201, [], nil), (56, 4, 0.3, [], nil), (60, 0, 0.4, [], nil)]),
            ("early right held beyond 500ms", [(56, 2, 0, [], nil), (60, 6, 0.1, [], nil), (56, 4, 0.2, [], nil), (60, 0, 0.501, [], nil)]),
            ("early right then late left release", [(56, 2, 0, [], nil), (60, 6, 0.1, [], nil), (56, 4, 0.6, [], nil), (60, 0, 0.7, [], nil)]),
            ("held on activation", Array(base.dropFirst())),
            ("non-Shift keycode", [(59, 2, 0, [], nil)] + Array(base.dropFirst())),
            ("duplicate first press", [base[0], (56, 6, 0.05, [], true), base[2], base[3]]),
            ("newer duplicate press", [base[0], (56, 2, 0.025, [], true)] + Array(base.dropFirst())),
            ("equal timestamp", [base[0], (60, 6, 0, [], true), base[2], base[3]]),
            ("first press aggregate false", [(56, 2, 0, [], false)] + Array(base.dropFirst())),
            ("second press aggregate false", [base[0], (60, 6, 0.05, [], false), base[2], base[3]]),
            ("first release aggregate false", [base[0], base[1], (56, 4, 0.1, [], false), base[3]]),
            ("wrong remaining release", [base[0], base[1], base[2], (56, 0, 0.15, [], false)]),
            ("aggregate held at final release", [base[0], base[1], base[2], (60, 0, 0.15, [], true)]),
            ("repress before all up", Array(base.prefix(3)) + [(56, 6, 0.11, [], nil), (56, 4, 0.12, [], nil), base[3]])
        ]
        for index in 0..<4 {
            if index < 3 {
                var duplicate = base; duplicate.insert(base[index], at: index + 1)
                scenarios.append(("duplicate transition \(index)", duplicate))
            }
            for invalid in [-1.0, Double.nan, Double.infinity, -Double.infinity] {
                var steps = base; steps[index].2 = invalid
                scenarios.append(("invalid timestamp \(index) \(invalid)", steps))
            }
        }
        var backwards = base; backwards[2].2 = 0.01
        scenarios.append(("backward timestamp", backwards))
        for modifier: NSEvent.ModifierFlags in [.control, .option, .command, .function, .capsLock] {
            var held = base
            for index in held.indices { held[index].3 = modifier }
            scenarios.append(("combined \(modifier.rawValue)", held))
            var interrupted = base
            interrupted.insert((59, 6, 0.07, modifier, nil), at: 2)
            interrupted.insert((59, 6, 0.08, [], nil), at: 3)
            scenarios.append(("modifier interruption \(modifier.rawValue)", interrupted))
        }
        for stripped in [false, true] {
          for (name, steps) in scenarios {
            let (client, controller, _) = historicalFixture(textView: true)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            let origin = gestureTime; gestureTime += 2
            for (key, sides, time, extra, aggregate) in steps {
                let timestamp = time.isFinite && time >= 0 ? time + origin : time
                precondition(!flags(key, sides: stripped ? 0 : sides, time: timestamp, controller, client, extra: extra, aggregate: aggregate ?? (sides != 0)), name)
            }
            precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "rejected gesture edited: \(name)")
            precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0, "rejected gesture queried document: \(name)")
            expectRange(client.nativeSelection, NSRange(location: 5, length: 0), "rejected gesture caret \(name)")
          }
        }
        let (control, bridge, _) = historicalFixture(textView: true)
        let origin = gestureTime; gestureTime += 2
        heldShift(bridge, control, time: origin)
        expectMark(control, at: 4, text: "dkssud", "equivalent fixture succeeds with the new held-left grammar")
        print("Held Shift rejected \(scenarios.count * 2) native event scenarios with normalized device bits; held-left control passed.")
    }

    private static func testHeldShiftInterruption() {
        // Right release/repress cannot salvage another-modifier interruption.
        let (client, controller, start) = historicalFixture(textView: true)
        let time = gestureTime; gestureTime += 2
        let marks = client.setMarkedTextCallCount
        _ = flags(56, sides: 2, time: time, controller, client)
        _ = flags(60, sides: 6, time: time + 0.05, controller, client)
        _ = flags(59, sides: 6, time: time + 0.06, controller, client, extra: .control)
        _ = flags(59, sides: 6, time: time + 0.07, controller, client)
        _ = flags(60, sides: 2, time: time + 0.08, controller, client)
        _ = flags(60, sides: 6, time: time + 0.09, controller, client)
        _ = flags(56, sides: 4, time: time + 0.1, controller, client)
        _ = flags(60, sides: 0, time: time + 0.15, controller, client)
        precondition(client.setMarkedTextCallCount == marks && client.documentText == "앞😀 안녕 hello ")
        heldShift(controller, client)
        expectMark(client, at: start, text: "dkssud", "full release permits a fresh gesture without invalidating history")
    }

    private static func testHeldShiftLifecycle() {
        for transition in ["commit", "activate", "deactivate", "secure", "wrong owner"] {
            let (client, controller, _) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 2
            _ = flags(56, sides: 2, time: time, controller, client)
            _ = flags(60, sides: 6, time: time + 0.05, controller, client)
            let other = RecordingClient(text: "other")
            switch transition {
            case "commit": controller.commitComposition(client)
            case "activate": controller.activateServer(client)
            case "deactivate": controller.deactivateServer(client); controller.activateServer(client)
            case "secure": controller.simulatedSecureInputEnabled = true
            default: _ = flags(56, sides: 4, time: time + 0.06, controller, other)
            }
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            _ = flags(60, sides: 2, time: time + 0.4, controller, client)
            controller.simulatedSecureInputEnabled = false
            _ = flags(60, sides: 6, time: time + 0.5, controller, client)
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "\(transition) must cancel readiness even after a new post-threshold right DOWN")
            _ = flags(56, sides: 4, time: time + 0.6, controller, client)
            _ = flags(60, sides: 0, time: time + 0.7, controller, client)
            precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0)
            if transition == "secure" {
                heldShift(controller, client)
                precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "secure discard cannot resume historical candidate")
            }
            if transition == "commit" {
                heldShift(controller, client)
                expectMark(client, at: 4, text: "dkssud", "same-field commit preserves history, not pending gesture")
            }
        }
        let (a, ca, _) = historicalFixture(textView: true)
        let (b, cb, _) = historicalFixture(textView: true)
        let time = gestureTime; gestureTime += 2
        _ = flags(56, sides: 2, time: time, ca, a)
        _ = flags(60, sides: 6, time: time + 0.05, cb, b)
        _ = flags(56, sides: 4, time: time + 0.1, ca, a)
        _ = flags(60, sides: 0, time: time + 0.15, ca, a)
        _ = flags(56, sides: 4, time: time + 0.1, cb, b)
        _ = flags(60, sides: 0, time: time + 0.15, cb, b)
        precondition(a.documentText == "앞😀 안녕 hello " && b.documentText == a.documentText, "controllers cannot combine half gestures")
        heldShift(ca, a); heldShift(cb, b)
        expectMark(a, at: 4, text: "dkssud", "fresh A gesture")
        expectMark(b, at: 4, text: "dkssud", "fresh B gesture")
    }

    private static func testShiftEscapePassthrough() {
        for state in ["idle", "composing", "historical", "historical failed"] {
            let (client, controller, _) = historicalFixture(textView: true)
            var expected = "앞😀 안녕 hello "
            if state.hasPrefix("historical") {
                heldShift(controller, client)
                expected = "앞😀 dkssud hello "
                if state == "historical failed" { client.setIgnoreRangedInsertText(true) }
            } else if state == "composing" {
                client.setSelection(NSRange(location: client.documentText.utf16.count, length: 0))
                for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
                expected += "안녕"
            }
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            precondition(!press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: .shift), "ShiftEsc must reach host in \(state)")
            precondition(client.documentText == expected, "ShiftEsc must confirm, never cycle or cancel \(state)")
            if state == "historical failed" {
                expectMark(client, at: 4, text: "dkssud", "failed host confirmation has no compensating edit")
                client.setIgnoreRangedInsertText(false)
                let failedMarks = client.setMarkedTextCallCount, failedInserts = client.insertTextCallCount
                heldShift(controller, client)
                precondition(client.setMarkedTextCallCount == failedMarks && client.insertTextCallCount == failedInserts, "failed confirmation leaves no reusable candidate")
            } else {
                precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
            }
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts + (state == "idle" ? 0 : 1))
        }
        // Existing per-app plain-Esc passthrough must not disable held-left/right-tap gesture.
        let data = ProcessInfo.processInfo.environment["TACIT_HOME"]!
        let policy = URL(fileURLWithPath: data).appendingPathComponent("apps.json")
        precondition(!FileManager.default.fileExists(atPath: policy.path), "owned test HOME starts without app rules")
        try! Data("{\"client\":{\"escapeToApp\":true}}".utf8).write(to: policy)
        defer { try! FileManager.default.removeItem(at: policy) }
        let client = RecordingClient(textViewText: "")
        let controller = makeController(client)
        controller.activateServer(client)
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        precondition(!press("\u{1b}", keyCode: 53, controller: controller, client: client), "app keeps plain Esc policy")
        precondition(client.documentText == "안녕")
        client.setSelection(NSRange(location: 1, length: 0))
        heldShift(controller, client)
        expectMark(client, at: 0, text: "dkssud", "held-left/right-tap gesture remains available under escapeToApp policy")
    }

    private static func testHeldShiftEventClock() {
        let client = RecordingClient(textViewText: "")
        let controller = makeController(client)
        controller.activateServer(client)
        let time = gestureTime; gestureTime += 10
        precondition(press("A", keyCode: 0, controller: controller, client: client, timestamp: time + 1))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        heldShift(controller, client, time: time)
        precondition(client.documentText == "A" && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "a delayed hold predating keyDown must not cycle current composition")
        _ = flags(60, sides: 0, time: time + 1.5, controller, client)
        heldShift(controller, client, time: time + 2)
        precondition(client.setMarkedTextCallCount == marks + 1, "fresh chronological baseline and gesture still cycle")
        gestureTime = time + 10
        for suppressed in ["secure", "wrong owner"] {
            let client = RecordingClient(textViewText: "")
            let controller = makeController(client)
            controller.activateServer(client)
            precondition(press("d", keyCode: 0, controller: controller, client: client))
            let time = gestureTime; gestureTime += 20
            let other = RecordingClient(textViewText: "other")
            controller.simulatedSecureInputEnabled = suppressed == "secure"
            _ = flags(60, sides: 0, time: time + 5, controller, suppressed == "secure" ? client : other)
            controller.simulatedSecureInputEnabled = false
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            // This entire stream is later than ordinary input but older than the
            // suppressed event, including its apparently all-up baseline.
            _ = flags(60, sides: 0, time: time + 1, controller, client)
            heldShift(controller, client, time: time + 2)
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
            expectNoGestureReads(client, "\(suppressed) observations advance the non-resetting clock")
        }
    }

    private static func testHeldShiftApplyingClock() {
        for fullHold in [false, true] {
            let client = RecordingClient(textViewText: "")
            let controller = makeController(client)
            controller.activateServer(client)
            for key in "dkssu" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
            let time = gestureTime; gestureTime += 10
            var callbackCount = 0
            client.setMarkedTextCallback {
                callbackCount += 1
                if fullHold { heldShift(controller, client, time: time + 1) }
                else { precondition(!flags(56, sides: 2, time: time + 1, controller, client)) }
            }
            precondition(press("d", keyCode: 0, controller: controller, client: client, timestamp: time))
            client.setMarkedTextCallback(nil)
            precondition(callbackCount == 1)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            expectMark(client, at: 0, text: "안녕", "ignored callback modifiers cannot cycle")
            if fullHold {
                heldShift(controller, client, time: time + 1)
            } else {
                _ = flags(60, sides: 6, time: time + 1.05, controller, client)
                _ = flags(56, sides: 4, time: time + 1.1, controller, client)
                _ = flags(60, sides: 0, time: time + 1.15, controller, client)
            }
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "ignored hold cannot replay or resume after applying")
            _ = flags(60, sides: 0, time: time + 1.5, controller, client)
            heldShift(controller, client, time: time + 2)
            expectMark(client, at: 0, text: "dkssud", "fresh all-up after ignored hold permits cycling")
            precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
            gestureTime = time + 10
        }
    }

    private static func testShiftEscapeReadReentrancy() {
        for read in 1...10 {
            let (client, controller, _) = historicalFixture(textView: true)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            var fired = false
            onRead(client, number: read) {
                fired = true
                precondition(!press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: .shift))
            }
            heldShift(controller, client)
            precondition(fired, "exercise same-session invalidation at historical getter \(read)")
            precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "shortcut invalidation must prevent stale pre-edit proposal from editing at getter \(read)")
            heldShift(controller, client)
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "invalidated proposal cannot resume")
        }
    }

    private static func testShiftEscapeReentrancy() {
        for callback in ["ordinary mark", "ordinary insert", "historical mark", "historical insert"] {
            let historical = callback.hasPrefix("historical")
            let client: RecordingClient
            let controller: TestTacitController
            if historical {
                (client, controller, _) = historicalFixture(textView: true)
                if callback == "historical insert" { heldShift(controller, client) }
            } else {
                client = RecordingClient(textViewText: "앞😀 ")
                controller = makeController(client)
                controller.activateServer(client)
                for key in "dkssu" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
                if callback == "ordinary insert" { precondition(press("d", keyCode: 0, controller: controller, client: client)) }
            }
            let inserts = client.insertTextCallCount
            var count = 0
            let nested = {
                count += 1
                precondition(!press("\u{1b}", keyCode: 53, controller: controller, client: client, modifiers: .shift), "nested \(callback) ShiftEsc must reach host")
            }
            if callback.hasSuffix("mark") { client.setMarkedTextCallback(nested) }
            else { client.setInsertTextCallback(nested) }
            if historical {
                if callback.hasSuffix("mark") { heldShift(controller, client) }
                else { precondition(press("\r", keyCode: 36, controller: controller, client: client)) }
            } else if callback.hasSuffix("mark") {
                precondition(press("d", keyCode: 0, controller: controller, client: client))
            } else {
                controller.commitComposition(client)
            }
            client.setMarkedTextCallback(nil); client.setInsertTextCallback(nil)
            precondition(count == 1 && client.insertTextCallCount == inserts + 1, "\(callback) coalesces one guarded settlement")
            precondition(RecentRange.isAbsentMark(client.nativeMarkedRange), "\(callback) settles mark")
            precondition(client.documentText == (historical ? "앞😀 dkssud hello " : "앞😀 안녕"), "\(callback) must confirm, not cycle/cancel or lose text")
            expectRange(client.nativeSelection, NSRange(location: historical ? 10 : 6, length: 0), "\(callback) final native caret")
        }
    }

    private static func testShiftTypingAndShortcuts() {
        let normal = RecordingClient(textViewText: "")
        let owner = makeController(normal)
        owner.activateServer(normal)
        precondition(press("A", keyCode: 0, controller: owner, client: normal, modifiers: .shift))
        let ordinaryMarks = normal.setMarkedTextCallCount, ordinaryInserts = normal.insertTextCallCount
        let loneTime = gestureTime; gestureTime += 2
        normal.resetReadCounts()
        precondition(!flags(56, sides: 2, time: loneTime, owner, normal))
        precondition(!flags(56, sides: 0, time: loneTime + 0.1, owner, normal))
        precondition(!flags(59, sides: 0, time: loneTime + 0.2, owner, normal, extra: .control))
        precondition(!flags(59, sides: 0, time: loneTime + 0.3, owner, normal))
        precondition(normal.setMarkedTextCallCount == ordinaryMarks && normal.insertTextCallCount == ordinaryInserts)
        precondition(normal.selectionReadCount + normal.markedRangeReadCount + normal.substringReadCount + normal.lengthReadCount == 0, "ordinary modifiers cannot settle or query current composition")
        expectMark(normal, at: 0, text: "A", "ordinary lone Shift and Ctrl preserve mark")
        precondition(!press("!", keyCode: 18, controller: owner, client: normal, modifiers: .shift))
        normal.typeText("!")
        precondition(normal.documentText == "A!", "shifted symbol commits and reaches host unchanged")
        for afterBoth in [false, true] {
            let client = RecordingClient(textViewText: "")
            let controller = makeController(client)
            controller.activateServer(client)
            let time = gestureTime; gestureTime += 2
            _ = flags(60, sides: 0, time: time - 0.01, controller, client)
            _ = flags(56, sides: 2, time: time, controller, client)
            if afterBoth { _ = flags(60, sides: 6, time: time + 0.05, controller, client) }
            precondition(press("A", keyCode: 0, controller: controller, client: client, modifiers: .shift, timestamp: time + 0.055))
            if !afterBoth { _ = flags(60, sides: 6, time: time + 0.06, controller, client) }
            let text = client.documentText, mark = client.nativeMarkedRange
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            _ = flags(60, sides: 2, time: time + 0.4, controller, client)
            _ = flags(60, sides: 6, time: time + 0.5, controller, client)
            _ = flags(56, sides: 4, time: time + 0.6, controller, client)
            _ = flags(60, sides: 0, time: time + 0.7, controller, client)
            precondition(client.documentText == text && client.nativeMarkedRange == mark && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "uppercase cancels readiness, subsequent right presses and releases must not cycle")
            controller.commitComposition(client)
            precondition(client.documentText == "A", "Shift uppercase preserved")
        }
        for modifier: NSEvent.ModifierFlags in [.command, .control, .option, .function] {
            let (client, controller, _) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 2
            _ = flags(56, sides: 2, time: time, controller, client)
            _ = flags(60, sides: 6, time: time + 0.05, controller, client)
            let text = client.documentText, marks = client.setMarkedTextCallCount
            precondition(!press("A", keyCode: 0, controller: controller, client: client, modifiers: [modifier, .shift], timestamp: time + 0.075), "host shortcut must pass through")
            _ = flags(60, sides: 2, time: time + 0.4, controller, client)
            _ = flags(60, sides: 6, time: time + 0.5, controller, client)
            _ = flags(56, sides: 4, time: time + 0.6, controller, client)
            _ = flags(60, sides: 0, time: time + 0.7, controller, client)
            precondition(client.documentText == text && client.setMarkedTextCallCount == marks)
        }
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

    private static func testAdjacentZeroLengthFallback() {
        // Override only the public length getter; all other RecordingClient behavior,
        // including exact document reads and native coordinates, remains unchanged.
        let base: AnyClass = object_getClass(RecordingClient(text: ""))!
        let zeroLengthClass: AnyClass = objc_allocateClassPair(base, "ZeroLengthRecordingClient", 0)!
        let lengthSelector = #selector(RecordingClient.length)
        let originalLength = unsafeBitCast(method_getImplementation(class_getInstanceMethod(base, lengthSelector)!), to: (@convention(c) (AnyObject, Selector) -> Int).self)
        let zeroLength: @convention(block) (AnyObject) -> Int = { client in
            _ = originalLength(client, lengthSelector) // Preserve read callbacks and counters.
            return 0
        }
        precondition(class_addMethod(zeroLengthClass, #selector(RecordingClient.length), imp_implementationWithBlock(zeroLength), "q@:"))
        objc_registerClassPair(zeroLengthClass)

        let home = ProcessInfo.processInfo.environment["TACIT_TEST_HOME"]!
        let lexicon = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/tacit/lexicon.json")
        func evidence() -> NSDictionary? {
            guard FileManager.default.fileExists(atPath: lexicon.path) else { return nil }
            return try! JSONSerialization.jsonObject(with: Data(contentsOf: lexicon)) as? NSDictionary
        }
        func fixture() -> (RecordingClient, TestTacitController) {
            if FileManager.default.fileExists(atPath: lexicon.path) { try! FileManager.default.removeItem(at: lexicon) }
            let client = RecordingClient(text: "")
            client.setConformingRangeReadEchoes(true)
            let controller = makeController(client)
            controller.activateServer(client)
            for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
            precondition(!press(" ", keyCode: 49, controller: controller, client: client))
            client.typeText(" ")
            precondition(client.documentText == "안녕 ")
            expectRange(client.nativeSelection, NSRange(location: 3, length: 0), "host inserts the boundary at the real caret")
            object_setClass(client, zeroLengthClass)
            precondition(client.length() == 0 && client.supportsProperty(UInt32(kTSMDocumentSupportDocumentAccessPropertyTag)))
            var actual = NSRange(location: NSNotFound, length: 0)
            precondition(client.string(from: NSRange(location: 0, length: 3), actualRange: &actual) == "안녕 " && actual == NSRange(location: 0, length: 3))
            return (client, controller)
        }

        for useShift in [false, true] {
            let (client, controller) = fixture()
            let before = evidence()
            for (index, text) in ["dkssud ", "안녕 ", "dkssud "].enumerated() {
                if useShift {
                    heldShift(controller, client)
                } else {
                    precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client), "plain Esc \(index) must cycle the adjacent commit before any Backspace")
                }
                precondition(client.documentText == text, "adjacent cycle must retain the host delimiter")
                expectRange(client.nativeSelection, NSRange(location: text.utf16.count, length: 0), "adjacent cycle caret follows the delimiter")
                precondition(RecentRange.isAbsentMark(client.nativeMarkedRange), "adjacent cycle inserts rather than opening a historical mark")
                precondition(evidence() == before, "intermediate cycles must not learn")
            }
            controller.commitComposition(client)
            let settled = evidence()
            precondition((settled?["once"] as? [String: String])?["dkssud"] == "english", "settlement learns the final correction once")
            precondition((settled?["learned"] as? [String: String])?["dkssud"] == nil, "repeated cycles cannot promote a single correction")
            controller.commitComposition(client)
            precondition(evidence() == settled, "repeated settlement must not duplicate learning")
        }

        // Seven boundary-receipt reads precede the idle historical snapshot's
        // access, length, selection and raw mark getters, respectively.
        for scenario in [false, true].flatMap({ useShift in (8...11).map { (useShift, $0) } }) {
            let (useShift, read) = scenario
            for interruption in ["nested key", "secure", "owner"] {
                let (client, controller) = fixture()
                let other = RecordingClient(text: "other")
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                var fired = false
                onRead(client, number: read) {
                    fired = true
                    switch interruption {
                    case "nested key":
                        precondition(press("g", keyCode: 0, controller: controller, client: client))
                    case "secure": controller.simulatedSecureInputEnabled = true
                    default: controller.activateServer(other)
                    }
                    client.setReadCallback { preconditionFailure("superseded snapshot must stop reading") }
                }
                if useShift { heldShift(controller, client) }
                else { _ = press("\u{1b}", keyCode: 53, controller: controller, client: client) }
                client.setReadCallback(nil)
                precondition(fired, "exercise \(interruption) at snapshot getter \(read), Shift=\(useShift)")
                if interruption == "nested key" {
                    expectMark(client, at: 3, text: "ㅎ", "nested composition survives the superseded Esc")
                    precondition(client.documentText == "안녕 ㅎ" && client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
                } else {
                    precondition(client.documentText == "안녕 " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts, "\(interruption) must not dispatch stale Esc")
                    precondition(other.documentText == "other" && other.setMarkedTextCallCount == 0 && other.insertTextCallCount == 0)
                }
                controller.simulatedSecureInputEnabled = false
            }
        }

        do {
            let data = ProcessInfo.processInfo.environment["TACIT_HOME"]!
            let policy = URL(fileURLWithPath: data).appendingPathComponent("apps.json")
            precondition(!FileManager.default.fileExists(atPath: policy.path))
            try! Data("{\"client\":{\"escapeToApp\":true}}".utf8).write(to: policy)
            defer { try! FileManager.default.removeItem(at: policy) }
            let (client, controller) = fixture()
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount, before = evidence()
            precondition(!press("\u{1b}", keyCode: 53, controller: controller, client: client), "escapeToApp must pass plain Esc to the host")
            precondition(client.documentText == "안녕 " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts && evidence() == before, "escapeToApp must not edit or learn")
            expectRange(client.nativeSelection, NSRange(location: 3, length: 0), "escapeToApp preserves caret")
            // An app-owned Escape may already settle the adjacent window. Exercise
            // the explicit alternative on a fresh commit, not after that shortcut.
            let (shiftClient, shiftController) = fixture()
            let shiftMarks = shiftClient.setMarkedTextCallCount, shiftInserts = shiftClient.insertTextCallCount
            let shiftEvidence = evidence()
            heldShift(shiftController, shiftClient)
            precondition(shiftClient.documentText == "dkssud " && shiftClient.setMarkedTextCallCount == shiftMarks && shiftClient.insertTextCallCount == shiftInserts + 1, "explicit Shift correction must work even when the app owns Esc")
            precondition(RecentRange.isAbsentMark(shiftClient.nativeMarkedRange) && evidence() == shiftEvidence, "fallback changes only the adjacent word without historical ownership or early learning")
        }

        for scenario in [false, true].flatMap({ useShift in ["interior", "foreign mark", "changed word"].map { (useShift, $0) } }) {
            let (useShift, anomaly) = scenario
            let (client, controller) = fixture()
            switch anomaly {
            case "interior":
                client.setSelection(NSRange(location: 1, length: 0))
            case "foreign mark":
                client.setMarkedText(NSAttributedString(string: "안녕"), selectionRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 0, length: 2))
            default:
                client.setSelection(NSRange(location: 0, length: 1))
                client.typeText("나")
                client.setSelection(NSRange(location: 3, length: 0))
            }
            let text = client.documentText, selection = client.nativeSelection, mark = client.nativeMarkedRange
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount, before = evidence()
            if useShift { heldShift(controller, client) }
            else { _ = press("\u{1b}", keyCode: 53, controller: controller, client: client) }
            precondition(client.documentText == text && client.nativeSelection == selection && client.nativeMarkedRange == mark, "\(anomaly), Shift=\(useShift) must not be reopened or replaced")
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts && evidence() == before, "\(anomaly) must not edit or learn")
        }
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
        heldShift(controller, client)
        // Native modifier events pass through; the observable result is the exact edit.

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
        heldShift(controller, client)
        expectMark(client, at: start, text: "dkssud", "historical open must really mark the word")
        expectRange(client.selectedRange(), NSRange(location: start + 6, length: 0), "open caret before delimiter")
        precondition(client.documentText == "앞😀 dkssud hello ")
    }

    // These exercise the actual controller/FFI against the recording client; they do
    // not assert that every real host supplies the same document-access behavior.
    private static func testHistoricalWordEndSuffix() {
        let (client, controller, start) = historicalFixture(textView: true)
        // The host moves after a real navigation key. Metadata must preserve the
        // already observed idle baseline; there is no synthetic flagsChanged prime.
        precondition(!press("", keyCode: 123, controller: controller, client: client,
                            modifiers: [.function, .numericPad]))
        client.setSelection(NSRange(location: start + 2, length: 0))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        let time = gestureTime; gestureTime += 2
        client.resetReadCounts()
        precondition(!flags(56, sides: 0, time: time, controller, client, aggregate: true))
        expectNoGestureReads(client, "left DOWN after metadata navigation must not dispatch")
        precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
        precondition(!flags(60, sides: 0, time: time + 0.300, controller, client, aggregate: true))
        expectMark(client, at: start, text: "dkssud", "first right DOWN opens earlier word at its end")
        expectRange(client.nativeMarkedRange, NSRange(location: start, length: 6), "word-end mark")
        expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "word-end caret")
        precondition(client.documentText == "앞😀 dkssud hello " && client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
        precondition(!flags(60, sides: 0, time: time + 0.350, controller, client, aggregate: true))
        precondition(!flags(60, sides: 0, time: time + 0.400, controller, client, aggregate: true))
        expectMark(client, at: start, text: "안녕", "same left hold cycles the exact word")
        expectRange(client.nativeMarkedRange, NSRange(location: start, length: 2), "cycled mark")
        expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "cycled caret")
        precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks + 2 && client.insertTextCallCount == inserts)
        precondition(!flags(60, sides: 0, time: time + 0.450, controller, client, aggregate: true))
        precondition(!flags(56, sides: 0, time: time + 0.500, controller, client))
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 안녕 hello " && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "cancel returns to word end")
        precondition(client.setMarkedTextCallCount == marks + 2 && client.insertTextCallCount == inserts + 1)
        // No caret reset or hidden modifier prime after cancellation.
        heldShift(controller, client)
        expectMark(client, at: start, text: "dkssud", "retry from cancelled word end")
        precondition(client.documentText == "앞😀 dkssud hello " && client.setMarkedTextCallCount == marks + 3 && client.insertTextCallCount == inserts + 1)
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.documentText == "앞😀 dkssud hello " && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "Enter confirms before suffix")
        precondition(client.setMarkedTextCallCount == marks + 3 && client.insertTextCallCount == inserts + 2)
        heldShift(controller, client)
        expectMark(client, at: start, text: "안녕", "retry after Enter at new word end")
        precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks + 4 && client.insertTextCallCount == inserts + 2)
        controller.commitComposition(client)
        precondition(client.documentText == "앞😀 안녕 hello " && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "direct confirmation preserves suffix")
        precondition(client.setMarkedTextCallCount == marks + 4 && client.insertTextCallCount == inserts + 3)
    }

    private static func testHistoricalWordEndDirectCommit() {
        let client = RecordingClient(textViewText: "앞😀 ")
        client.setConformingRangeReadEchoes(true)
        let controller = makeController(client)
        controller.activateServer(client)
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        controller.commitComposition(client)
        let start = "앞😀 ".utf16.count
        precondition(client.documentText == "앞😀 안녕" && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "real direct commit ends at document end")
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        heldShift(controller, client)
        expectMark(client, at: start, text: "dkssud", "direct commit is ready at true document end")
        expectRange(client.nativeMarkedRange, NSRange(location: start, length: 6), "document-end mark")
        expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "document-end caret")
        precondition(client.documentText == "앞😀 dkssud" && client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 안녕" && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 2, length: 0), "document-end cancel caret")
        precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts + 1)
        heldShift(controller, client)
        expectMark(client, at: start, text: "dkssud", "document-end retry without priming")
        precondition(client.setMarkedTextCallCount == marks + 2 && client.insertTextCallCount == inserts + 1)
        precondition(!press(" ", keyCode: 49, controller: controller, client: client))
        precondition(client.documentText == "앞😀 dkssud" && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "Space confirms before host insertion")
        precondition(client.setMarkedTextCallCount == marks + 2 && client.insertTextCallCount == inserts + 2)
        client.typeText(" ")
        precondition(client.documentText == "앞😀 dkssud ")
    }

    private static func testHistoricalWordEndSingleLetter() {
        let client = RecordingClient(textViewText: "앞😀 ")
        client.setConformingRangeReadEchoes(true)
        let controller = makeController(client)
        controller.activateServer(client)
        precondition(press("a", keyCode: 0, controller: controller, client: client))
        precondition(!press(" ", keyCode: 49, controller: controller, client: client))
        client.typeText(" ")
        // The actual navigation event acknowledges the host-inserted boundary.
        precondition(!press("", keyCode: 123, controller: controller, client: client, modifiers: .function))
        let start = "앞😀 ".utf16.count
        precondition(client.documentText == "앞😀 a ")
        client.setSelection(NSRange(location: start + 1, length: 0))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        heldShift(controller, client)
        expectMark(client, at: start, text: "ㅁ", "single-letter word has an eligible end")
        expectRange(client.nativeMarkedRange, NSRange(location: start, length: 1), "single-letter mark")
        expectRange(client.nativeSelection, NSRange(location: start + 1, length: 0), "single-letter end caret")
        precondition(client.documentText == "앞😀 ㅁ " && client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 a " && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: start + 1, length: 0), "single-letter cancel caret")
        precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts + 1)
    }

    private static func testHistoricalWordEndNeighbors() {
        // Selection and word start remain excluded, independently of the end case.
        for selection in [NSRange(location: 4, length: 1), NSRange(location: 4, length: 0)] {
            let (client, controller, _) = historicalFixture(textView: true)
            client.setSelection(selection)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            heldShift(controller, client)
            precondition(client.documentText == "앞😀 안녕 hello " && RecentRange.isAbsentMark(client.nativeMarkedRange))
            expectRange(client.nativeSelection, selection, "selection/start must not open history")
            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
        }
        // At the latest word's post-delimiter caret the pre-existing adjacent
        // cycle remains distinct from historical word-end reopening.
        let client = RecordingClient(textViewText: "앞😀 ")
        client.setConformingRangeReadEchoes(true)
        let controller = makeController(client)
        controller.activateServer(client)
        for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        precondition(!press(" ", keyCode: 49, controller: controller, client: client))
        client.typeText(" ")
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        heldShift(controller, client)
        precondition(client.documentText == "앞😀 dkssud " && RecentRange.isAbsentMark(client.nativeMarkedRange))
        expectRange(client.nativeSelection, NSRange(location: client.documentText.utf16.count, length: 0), "adjacent cycle keeps post-delimiter caret")
        precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts + 1)
    }

    private static func testHistoricalCancelConfirmAndCycle() {
        let (client, controller, start) = historicalFixture()
        openHistorical(client, controller, start)
        heldShift(controller, client)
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
        heldShift(controller, client)
        let inserts = client.insertTextCallCount
        precondition(press("d", keyCode: 0, controller: controller, client: client))
        precondition(client.insertTextCallCount == inserts + 1, "other key confirms only once")
        precondition(client.documentText.hasSuffix(" hello "), "original event never rewrites the suffix")
    }

    private static func testEnglishHistoricalAlternative() {
        let (client, controller, start) = historicalFixture()
        let englishStart = start + "안녕 ".utf16.count
        client.setSelection(NSRange(location: englishStart + 1, length: 0))
        heldShift(controller, client)
        expectMark(client, at: englishStart, text: "ㅗ디ㅣㅐ", "hello must retain its Korean alternative even with Japanese enabled")
        precondition(client.documentText == "앞😀 안녕 ㅗ디ㅣㅐ ")
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
        precondition(client.documentText == "앞😀 안녕 hello " && client.nativeMarkedRange.location == NSNotFound)
    }

    private static func testSameFieldCommitAndImmediateFlipCapture() {
        let (client, controller, start) = historicalFixture()
        // Same-owner ordinary settlement retains history and its observed idle baseline.
        controller.commitComposition(client)
        openHistorical(client, controller, start)
        precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))

        client.setSelection(NSRange(location: client.documentText.utf16.count, length: 0))
        for key in "gksrmf" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        let wordStart = "앞😀 안녕 hello ".utf16.count
        controller.commitComposition(client)
        precondition(client.documentText == "앞😀 안녕 hello 한글" && client.nativeMarkedRange.location == NSNotFound)
        client.setSelection(NSRange(location: wordStart + 1, length: 0))
        heldShift(controller, client)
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
        heldShift(controller, client)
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
            heldShift(controller, client)
            precondition(client.documentText == text, "\(failure) must not replace the document")
            precondition(client.nativeMarkedRange.location == NSNotFound, "\(failure) must not claim a native mark")
            client.setIgnoreRangedMarkedText(false)
            client.setWrongActualRange(false)
            client.setPartialDocumentReads(false)
            client.setDocumentAccessSupported(true)
            let marks = client.setMarkedTextCallCount
            heldShift(controller, client)
            precondition(client.setMarkedTextCallCount == marks, "failed ownership must not revive from a matching echo")
        }
        let (client, controller, start) = historicalFixture()
        openHistorical(client, controller, start)
        client.setIgnoreRangedInsertText(true)
        let inserts = client.insertTextCallCount
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.insertTextCallCount == inserts + 1 && client.documentText == "앞😀 dkssud hello ")
        let marks = client.setMarkedTextCallCount
        heldShift(controller, client)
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
            heldShift(controller, client)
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
        heldShift(controller, client)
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
        heldShift(controller, client)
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
        heldShift(controller, client)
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
        heldShift(controller, client)
        expectOwnedHostMark(client, text: "안녕", "full loop open")
        heldShift(controller, client)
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
        heldShift(controller, client)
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
        heldShift(controller, client)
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
        heldShift(controller, client)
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
        heldShift(controller, client)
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
            heldShift(controller, client)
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
                heldShift(controller, a)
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

    private static func testNavigationFunctionMetadata() {
        for code: UInt16 in [123, 124, 125, 126, 115, 119, 116, 121] {
            for metadata: NSEvent.ModifierFlags in [.numericPad, .function, [.function, .numericPad], []] {
                let repetitions = (123...126).contains(Int(code)) ? [1, 3] : [1]
                for count in repetitions {
                    for cycle in [false, true] {
                        let (client, controller, start) = historicalFixture(textView: true)
                        for index in 0..<count {
                            precondition(!press("", keyCode: code, controller: controller, client: client, modifiers: metadata, repeating: index > 0))
                        }
                        // The host moves the caret; no key or manufactured all-up
                        // may repair readiness between tested navigation and left DOWN.
                        client.setSelection(NSRange(location: start + 1, length: 0))
                        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                        if cycle {
                            let time = gestureTime; gestureTime += 2
                            client.resetReadCounts()
                            precondition(!flags(56, sides: 0, time: time, controller, client, aggregate: true))
                            expectNoGestureReads(client, "navigation must preserve idle, not dispatch on left DOWN")
                            precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
                            precondition(!flags(60, sides: 0, time: time + 0.300, controller, client, aggregate: true))
                        } else {
                            precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client))
                        }
                        expectMark(client, at: start, text: "dkssud", "first right DOWN after navigation \(code)/\(metadata.rawValue)/\(count) retains owned history")
                        expectRange(client.nativeMarkedRange, NSRange(location: start, length: 6), "navigation opens only the word")
                        expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "metadata navigation exact caret")
                        precondition(client.documentText == "앞😀 dkssud hello " && client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
                    }
                }
            }
        }
        for shortcut: NSEvent.ModifierFlags in [.command, .control, .option] {
            let (client, controller, start) = historicalFixture(textView: true)
            _ = press("", keyCode: 123, controller: controller, client: client, modifiers: [shortcut, .function, .numericPad])
            client.setSelection(NSRange(location: start + 1, length: 0))
            let marks = client.setMarkedTextCallCount
            _ = flags(63, sides: 0, time: gestureTime, controller, client); gestureTime += 1
            heldShift(controller, client)
            precondition(client.setMarkedTextCallCount == marks && client.documentText == "앞😀 안녕 hello ", "modified shortcuts still invalidate history")
        }
        let (client, controller, start) = historicalFixture(textView: true)
        precondition(!press("g", keyCode: 5, controller: controller, client: client, modifiers: .function))
        client.setSelection(NSRange(location: start + 1, length: 0))
        let marks = client.setMarkedTextCallCount
        _ = flags(63, sides: 0, time: gestureTime, controller, client); gestureTime += 1
        heldShift(controller, client)
        precondition(client.setMarkedTextCallCount == marks && client.documentText == "앞😀 안녕 hello ", "Fn+letter is not navigation")
    }

    private static func testNavigationMetadataBlocked() {
        for metadata: NSEvent.ModifierFlags in [.numericPad, .function, [.function, .numericPad]] {
            // No ordinary key or all-up has ever established idle for this controller.
            let fresh = RecordingClient(textViewText: "preexisting text")
            let initial = makeController(fresh)
            initial.activateServer(fresh)
            precondition(!press("", keyCode: 123, controller: initial, client: fresh, modifiers: metadata))
            fresh.resetReadCounts()
            heldShift(initial, fresh)
            expectNoGestureReads(fresh, "metadata navigation cannot rearm initial blocked state")
            precondition(fresh.documentText == "preexisting text" && fresh.setMarkedTextCallCount == 0 && fresh.insertTextCallCount == 0)

            let (client, controller, start) = historicalFixture(textView: true)
            let time = gestureTime; gestureTime += 10
            // An actual Fn flagsChanged press is not navigation metadata.
            precondition(!flags(63, sides: 0, time: time, controller, client, extra: .function))
            precondition(!press("", keyCode: 123, controller: controller, client: client, modifiers: metadata, timestamp: time + 0.1))
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            _ = flags(56, sides: 0, time: time + 1, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 1.3, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 1.4, controller, client, aggregate: true)
            _ = flags(60, sides: 0, time: time + 2, controller, client, aggregate: true)
            expectNoGestureReads(client, "metadata navigation cannot revive an actual Fn-interrupted lifetime")
            precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
            _ = flags(56, sides: 0, time: time + 3, controller, client)
            heldShift(controller, client, time: time + 4)
            expectMark(client, at: start, text: "dkssud", "real all-up and fresh hold recover after Fn interruption")
        }
        for modifier: NSEvent.ModifierFlags in [.shift, .control, .option, .command, .capsLock, .help] {
            for metadata: NSEvent.ModifierFlags in [.numericPad, .function, [.function, .numericPad]] {
                let (client, controller, _) = historicalFixture(textView: true)
                let time = gestureTime; gestureTime += 3
                let code: UInt16 = modifier == .shift ? 56 : modifier == .control ? 59 : modifier == .option ? 58 : modifier == .command ? 55 : modifier == .capsLock ? 57 : 114
                _ = flags(code, sides: 0, time: time, controller, client, extra: modifier)
                precondition(!press("", keyCode: 123, controller: controller, client: client, modifiers: metadata.union(modifier), timestamp: time + 0.1))
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                client.resetReadCounts()
                heldShift(controller, client, time: time + 1)
                expectNoGestureReads(client, "actual modifier navigation is not an idle-preserving metadata event")
                precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
            }
        }
        do {
            let (client, controller, _) = historicalFixture(textView: true)
            precondition(!press("g", keyCode: 5, controller: controller, client: client, modifiers: .function))
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            client.resetReadCounts()
            heldShift(controller, client)
            expectNoGestureReads(client, "Fn+letter cannot preserve idle even if history also refuses it")
            precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
        }
        // Ordinary flags-empty keyDown still establishes idle from blocked state.
        let (client, controller, start) = historicalFixture(textView: true)
        let time = gestureTime; gestureTime += 3
        _ = flags(63, sides: 0, time: time, controller, client, extra: .function)
        precondition(!press("", keyCode: 123, controller: controller, client: client, timestamp: time + 0.1))
        heldShift(controller, client, time: time + 1)
        expectMark(client, at: start, text: "dkssud", "plain navigation keeps ordinary keyDown rearming semantics")
    }

    private static func testNavigationMetadataInterruptions() {
        for phase in ["left", "early-right", "fired-right", "right-up"] {
            for metadata: NSEvent.ModifierFlags in [.numericPad, .function, [.function, .numericPad]] {
                let (client, controller, start) = historicalFixture(textView: true)
                let time = gestureTime; gestureTime += 5
                _ = flags(56, sides: 0, time: time, controller, client, aggregate: true)
                if phase != "left" {
                    _ = flags(60, sides: 0, time: time + (phase == "early-right" ? 0.05 : 0.35), controller, client, aggregate: true)
                }
                if phase == "fired-right" || phase == "right-up" {
                    expectMark(client, at: start, text: "dkssud", "interruption fixture must first fire")
                }
                if phase == "right-up" {
                    _ = flags(60, sides: 0, time: time + 0.4, controller, client, aggregate: true)
                }
                precondition(!press("", keyCode: 123, controller: controller, client: client, modifiers: metadata, timestamp: time + 0.5))
                // Navigation can settle an already-open historical mark. Snapshot
                // after that legitimate edit, then forbid any same-left recovery.
                let original = client.documentText
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                client.resetReadCounts()
                _ = flags(60, sides: 0, time: time + 1, controller, client, aggregate: true)
                _ = flags(60, sides: 0, time: time + 1.1, controller, client, aggregate: true)
                _ = flags(60, sides: 0, time: time + 2, controller, client, aggregate: true)
                expectNoGestureReads(client, "metadata navigation interrupts active \(phase), even long after threshold")
                precondition(client.documentText == original && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
            }
        }
    }

    private static func testNavigationMetadataClock() {
        for metadata: NSEvent.ModifierFlags in [.numericPad, .function, [.function, .numericPad]] {
            for invalid in ["negative", "replayed", "older", "nan", "infinite", "negative-infinite"] {
                let (client, controller, start) = historicalFixture(textView: true)
                let time = gestureTime; gestureTime += 10
                _ = flags(60, sides: 0, time: time, controller, client)
                let timestamp: TimeInterval
                switch invalid {
                case "negative": timestamp = -1
                case "replayed": timestamp = time
                case "older": timestamp = time - 1
                case "nan": timestamp = .nan
                case "infinite": timestamp = .infinity
                default: timestamp = -.infinity
                }
                precondition(!press("", keyCode: 123, controller: controller, client: client, modifiers: metadata, timestamp: timestamp))
                // Even later valid metadata cannot repair the lost idle evidence.
                precondition(!press("", keyCode: 124, controller: controller, client: client, modifiers: metadata, timestamp: time + 0.1))
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                client.resetReadCounts()
                _ = flags(56, sides: 0, time: time + 1, controller, client, aggregate: true)
                _ = flags(60, sides: 0, time: time + 1.3, controller, client, aggregate: true)
                _ = flags(60, sides: 0, time: time + 1.4, controller, client, aggregate: true)
                _ = flags(60, sides: 0, time: time + 2, controller, client, aggregate: true)
                expectNoGestureReads(client, "\(invalid) navigation timestamp must block, not preserve or recreate idle")
                precondition(client.documentText == "앞😀 안녕 hello " && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
                _ = flags(56, sides: 0, time: time + 3, controller, client)
                heldShift(controller, client, time: time + 4)
                expectMark(client, at: start, text: "dkssud", "fresh real all-up recovers after \(invalid) navigation")
                expectRange(client.nativeSelection, NSRange(location: start + 6, length: 0), "clock recovery exact caret")
                precondition(client.documentText == "앞😀 dkssud hello " && client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
            }
        }
    }

    private static func testActivationSameOwnerReentrancy() {
        for read in 1...2 {
            let client = RecordingClient(textViewText: "A:")
            let controller = makeController(client)
            var fired = false
            onRead(client, number: read) {
                fired = true
                client.resetReadCounts()
                precondition(!press("g", keyCode: 0, controller: controller, client: client), "activation must not publish ownership before policy initialization")
                precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0)
                precondition(client.setMarkedTextCallCount == 0 && client.insertTextCallCount == 0)
                client.typeText("g") // The host handles the unchanged, unowned key once.
            }
            controller.activateServer(client)
            precondition(fired && client.documentText == "A:g" && client.nativeMarkedRange.length == 0)
            expectRange(client.nativeSelection, NSRange(location: 3, length: 0), "activation preserves host insertion")
            precondition(!press(" ", keyCode: 49, controller: controller, client: client))
            client.typeText(" ")
            for key in "gksrnr" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
            expectMark(client, at: 4, text: "한국", "subsequent initialized composition retains every input")
            expectRange(client.nativeSelection, NSRange(location: 6, length: 0), "activation subsequent composition caret")
            precondition(client.documentText == "A:g 한국")
        }
    }

    private static func testHistoricalSameOwnerReentrancy() {
        for cycle in [true, false] {
            for read in 1...10 {
                let (client, controller, _) = historicalFixture(textView: true)
                let original = client.documentText
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                var fired = false
                onRead(client, number: read) {
                    fired = true
                    precondition(press("g", keyCode: 0, controller: controller, client: client))
                    client.setReadCallback { preconditionFailure("superseded historical snapshot must stop reading") }
                }
                if cycle { heldShift(controller, client) }
                else { precondition(press("\u{1b}", keyCode: 53, controller: controller, client: client)) }
                client.setReadCallback(nil)
                precondition(fired, "must exercise historical getter \(read)")
                if read <= 5 {
                    precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts)
                    expectMark(client, at: 5, text: "g", "historical read preserves nested composition")
                } else {
                    // Pending core edits consume nested ordinary input without mutating.
                    // The superseded proposal must be cancelled, not left blocking typing.
                    precondition(client.documentText == original && client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts)
                    precondition(press("g", keyCode: 0, controller: controller, client: client), "abandoned proposal must not strand ordinary input")
                }
                for key in "ksrnr" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
                expectMark(client, at: 5, text: "한국", "historical supersession retains exact newer provenance")
                expectRange(client.nativeSelection, NSRange(location: 7, length: 0), "historical supersession caret")
                precondition(client.documentText == "앞😀 안한국녕 hello ")
            }
        }
    }

    private static func testOrdinarySameOwnerReentrancy() {
        for read in [4, 1, 2, 3] {
            let client = RecordingClient(textViewText: "A:")
            let controller = makeController(client)
            controller.activateServer(client)
            var fired = false
            onRead(client, number: read) {
                fired = true
                precondition(press("g", keyCode: 0, controller: controller, client: client))
                if read != 4 { client.setReadCallback { preconditionFailure("superseded ordinary context must stop reading") } }
            }
            precondition(press("d", keyCode: 0, controller: controller, client: client), "superseded same-owner key must not fall through to host")
            client.setReadCallback(nil)
            precondition(fired && client.setMarkedTextCallCount == 1 && client.insertTextCallCount == 0)
            expectMark(client, at: 2, text: "g", "ordinary read preserves nested mark")
            for key in "ksrnr" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
            expectMark(client, at: 2, text: "한국", "ordinary supersession preserves engine provenance")
            expectRange(client.nativeSelection, NSRange(location: 4, length: 0), "ordinary supersession caret")
            precondition(client.documentText == "A:한국")
        }
    }

    private static func testCaptureSameOwnerReentrancy() {
        for cycle in [false, true] {
            for read in 1...4 {
                let client = RecordingClient(textViewText: "A:")
                let controller = makeController(client)
                controller.activateServer(client)
                for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
                precondition(!press(" ", keyCode: 49, controller: controller, client: client))
                client.typeText(" ")
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                var fired = false
                onRead(client, number: read) {
                    fired = true
                    precondition(press("g", keyCode: 0, controller: controller, client: client))
                    if read > 1 {
                        client.setReadCallback { preconditionFailure("superseded capture must stop reading the same owner") }
                    }
                }
                if cycle { heldShift(controller, client) }
                else { _ = press("d", keyCode: 0, controller: controller, client: client) }
                client.setReadCallback(nil)
                precondition(fired, "must exercise same-owner capture getter \(read)")
                precondition(client.setMarkedTextCallCount == marks + 1 && client.insertTextCallCount == inserts,
                             "superseded outer event must not dispatch or settle the newer mark")
                expectMark(client, at: 5, text: "ㅎ", "nested letter remains owned")
                for key in "ksrnr" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
                expectMark(client, at: 5, text: "한국", "capture must preserve newer same-owner engine provenance")
                expectRange(client.nativeSelection, NSRange(location: 7, length: 0), "newer composition retains exact collapsed caret")
                precondition(client.documentText == "A:안녕 한국")
            }
        }
        // A callback with no newer composition must not strand the pending receipt.
        // Word capture runs inside applying and coalesces commit; boundary capture is idle.
        for boundary in [false, true] {
            for read in 1...4 {
                let client = RecordingClient(textViewText: "A:")
                let controller = makeController(client)
                controller.activateServer(client)
                for key in "dkssud" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
                if boundary {
                    precondition(!press(" ", keyCode: 49, controller: controller, client: client))
                    client.typeText(" ")
                }
                var fired = false
                onRead(client, number: read) { fired = true; controller.commitComposition(client) }
                if boundary { _ = press("", keyCode: 124, controller: controller, client: client) }
                else {
                    precondition(!press(" ", keyCode: 49, controller: controller, client: client))
                    client.typeText(" ")
                    _ = press("", keyCode: 124, controller: controller, client: client)
                }
                precondition(fired)
                precondition(client.documentText == "A:안녕 " && client.insertTextCallCount == 1,
                             "nested commit must not duplicate insertion")
                // Commit cancels readiness; witness all-up after the callback before cycling.
                _ = press("", keyCode: 124, controller: controller, client: client)
                client.setSelection(NSRange(location: 3, length: 0))
                heldShift(controller, client)
                expectMark(client, at: 2, text: "dkssud", "nested idle/deferred commit preserves capture eligibility")
                precondition(client.documentText == "A:dkssud ")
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

    private static let localZeroExtentClass: AnyClass = {
        let base: AnyClass = object_getClass(RecordingClient(text: ""))!
        let subclass: AnyClass = objc_allocateClassPair(base, "LocalZeroExtentRecordingClient", 0)!
        let selector = #selector(RecordingClient.length)
        let original = unsafeBitCast(method_getImplementation(class_getInstanceMethod(base, selector)!),
                                     to: (@convention(c) (AnyObject, Selector) -> Int).self)
        let zero: @convention(block) (AnyObject) -> Int = { client in
            _ = original(client, selector)
            return 0
        }
        precondition(class_addMethod(subclass, selector, imp_implementationWithBlock(zero), "q@:"))
        objc_registerClassPair(subclass)
        return subclass
    }()

    private static var localLexicon: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["TACIT_TEST_HOME"]!)
            .appendingPathComponent("Library/Application Support/tacit/lexicon.json")
    }

    private static func localLearning() -> NSDictionary? {
        guard FileManager.default.fileExists(atPath: localLexicon.path) else { return nil }
        return try! JSONSerialization.jsonObject(with: Data(contentsOf: localLexicon)) as? NSDictionary
    }

    private static func localFixture(keys: String = "gksrmf", prefix: String = "", suffix: String = "",
                                     delayed: Bool = false,
                                     delimiter: String = " ",
                                     configure: ((RecordingClient, TestTacitController) -> Void)? = nil) -> (RecordingClient, TestTacitController) {
        precondition(delimiter == " " || delimiter == ",")
        if FileManager.default.fileExists(atPath: localLexicon.path) { try! FileManager.default.removeItem(at: localLexicon) }
        let client = RecordingClient(text: prefix + suffix)
        client.setConformingRangeReadEchoes(true)
        object_setClass(client, localZeroExtentClass)
        client.setSelection(NSRange(location: prefix.utf16.count, length: 0))
        let controller = makeController(client)
        controller.capturesReconversionTimers = true
        configure?(client, controller)
        controller.activateServer(client)
        for key in keys { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        // The native word insertion has issued, but the immediate receipt is partial.
        client.setPartialDocumentReads(delayed)
        let delimiterKeyCode: UInt16 = delimiter == "," ? 43 : 49
        precondition(!press(delimiter, keyCode: delimiterKeyCode, controller: controller, client: client))
        client.typeText(delimiter)
        client.setPartialDocumentReads(false)
        return (client, controller)
    }

    private static func explicitCycle(_ client: RecordingClient, _ controller: TestTacitController,
                                      repeating: Bool = false) -> Bool {
        press(" ", keyCode: 49, controller: controller, client: client, modifiers: .shift, repeating: repeating)
    }

    private static func testExplicitShiftSpace() {
        let (client, controller, start) = historicalFixture(textView: true)
        precondition(explicitCycle(client, controller))
        expectMark(client, at: start, text: "dkssud", "explicit shortcut retains full-length native historical pathway")
        precondition(client.documentText == "앞😀 dkssud hello ")
        let current = RecordingClient(text: "")
        current.setConformingRangeReadEchoes(true)
        let composing = makeController(current)
        composing.activateServer(current)
        for key in "gksrmf" { precondition(press(String(key), keyCode: 0, controller: composing, client: current)) }
        precondition(explicitCycle(current, composing))
        expectMark(current, at: 0, text: "gksrmf", "explicit shortcut also cycles current composition, without typing Space")
    }

    private static func testExplicitShiftSpaceIdle() {
        let client = RecordingClient(text: "")
        let controller = makeController(client)
        controller.activateServer(client)
        precondition(explicitCycle(client, controller), "enabled no-target ShiftSpace is reserved without inserting Space")
        precondition(press(" ", keyCode: 49, controller: controller, client: client, modifiers: .option))
        precondition(!explicitCycle(client, controller), "paused input passes ShiftSpace to host")
        precondition(client.insertTextCallCount == 0 && client.setMarkedTextCallCount == 0)
        let policy = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TACIT_HOME"]!).appendingPathComponent("apps.json")
        precondition(!FileManager.default.fileExists(atPath: policy.path))
        try! Data("{\"client\":{\"enabled\":false}}".utf8).write(to: policy)
        defer { try! FileManager.default.removeItem(at: policy) }
        let disabled = makeController(client)
        disabled.activateServer(client)
        precondition(!explicitCycle(client, disabled), "disabled policy passes ShiftSpace to host")
        for modifiers: NSEvent.ModifierFlags in [[.shift, .control], [.shift, .command], [.shift, .function]] {
            precondition(!press(" ", keyCode: 49, controller: disabled, client: client, modifiers: modifiers))
        }
    }

    private static func japanesePackEnabled() -> Bool {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TACIT_HOME"]!)
            .appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let languages = object["languages"] as? [String] else { return false }
        return languages.contains("ja")
    }

    private static func testExplicitShiftSpaceJapaneseConversion() {
        guard japanesePackEnabled() else { return }
        let client = RecordingClient(text: "")
        client.setConformingRangeReadEchoes(true)
        let controller = makeController(client)
        controller.activateServer(client)
        for key in "henkan" {
            precondition(press(String(key), keyCode: 0, controller: controller, client: client))
        }
        expectMark(client, at: 0, text: "へんかn", "Japanese preview precedes conversion")
        precondition(press(" ", keyCode: 49, controller: controller, client: client),
                     "Space opens candidate conversion")
        let first = nativeMarkedText(client)
        precondition(first == "変換", "Space must open candidate conversion")
        precondition(press("\u{00a0}", keyCode: 49, controller: controller, client: client, modifiers: .shift),
                     "Shift+Space is reserved even when the layout emits a nonbreaking space")
        let next = nativeMarkedText(client)
        precondition(next == "返還", "Shift+Space must advance, not cancel candidate conversion to kana")
        precondition(press("\r", keyCode: 36, controller: controller, client: client))
        precondition(client.documentText == next, "Enter commits the advanced candidate")
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
    }

    private static func testLocalGeneralWords() {
        for modifiers: NSEvent.ModifierFlags in [[.shift, .control], [.shift, .command], [.shift, .function]] {
            let (client, controller) = localFixture()
            let text = client.documentText, inserts = client.insertTextCallCount
            precondition(!press(" ", keyCode: 49, controller: controller, client: client, modifiers: modifiers))
            precondition(client.documentText == text && client.insertTextCallCount == inserts, "extra modifiers are not explicit reconversion")
        }
        for (keys, word, alternative) in [("gksrmf", "한글", "gksrmf"), ("hello", "hello", "ㅗ디ㅣㅐ"), ("dkssud", "안녕", "dkssud")] {
            let prefix = "앞😀 ", suffix = "뒤🚀 existing"
            let (client, controller) = localFixture(keys: keys, prefix: prefix, suffix: suffix)
            precondition(client.documentText == prefix + word + " " + suffix)
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            precondition(explicitCycle(client, controller))
            precondition(client.documentText == prefix + alternative + " " + suffix)
            precondition(client.insertTextCallCount == inserts + 1 && client.setMarkedTextCallCount == marks)
            expectRange(client.nativeSelection, NSRange(location: prefix.utf16.count + alternative.utf16.count, length: 0), "local word-only replacement caret precedes unchanged delimiter")
            precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
            let learned = localLearning()
            for _ in 0..<12 { precondition(explicitCycle(client, controller)) }
            precondition(localLearning() == learned, "one occurrence cannot promote repeated toggles or baseline returns")
        }
    }

    private static func testLocalDelayedCaptureIntent() {
        do {
            let (client, controller) = localFixture(delayed: true)
            let text = client.documentText, inserts = client.insertTextCallCount
            controller.drainReconversionTimers()
            precondition(client.documentText == text && client.insertTextCallCount == inserts,
                         "read settlement alone never performs unsolicited replacement")
            precondition(localLearning() == nil)
        }
        for moveLeft in [false, true] {
            let (client, controller) = localFixture(prefix: "😀 ", suffix: "suffix🚀", delayed: true)
            let original = client.documentText
            controller.commitComposition(client) // Same-owner idle callbacks are not edits.
            if moveLeft {
                precondition(!press("", keyCode: 123, controller: controller, client: client))
                client.setSelection(NSRange(location: client.nativeSelection.location - 1, length: 0))
            }
            let inserts = client.insertTextCallCount
            precondition(explicitCycle(client, controller))
            precondition(explicitCycle(client, controller, repeating: true))
            precondition(client.documentText == original && client.insertTextCallCount == inserts)
            precondition(controller.reconversionTimers.first?.0 == 0.050)
            controller.fireReconversionTimer()
            precondition(client.documentText == "😀 gksrmf suffix🚀", "early intent executes automatically after current word+delimiter proof")
            precondition(client.insertTextCallCount == inserts + 1)
            controller.drainReconversionTimers()
            precondition(client.insertTextCallCount == inserts + 1)
        }
        let (client, controller) = localFixture(delayed: true)
        precondition(explicitCycle(client, controller))
        client.setWrongActualRange(true)
        controller.fireReconversionTimer()
        precondition(controller.reconversionTimers.first?.0 == 0.150)
        client.setWrongActualRange(false)
        controller.fireReconversionTimer()
        precondition(client.documentText == "gksrmf ", "unavailable 50ms read can settle at bounded 200ms attempt")
    }

    private static func testLocalCaptureInterruptions() {
        for failure in ["key", "focus", "secure", "selection", "mark", "word", "second left"] {
            let (client, controller) = localFixture(delayed: true)
            precondition(explicitCycle(client, controller))
            let inserts = client.insertTextCallCount
            let other = RecordingClient(text: "other")
            switch failure {
            case "key": precondition(press("d", keyCode: 0, controller: controller, client: client))
            case "focus": controller.activateServer(other)
            case "secure": controller.simulatedSecureInputEnabled = true
            case "selection": client.setSelection(NSRange(location: 1, length: 1))
            case "mark": client.setMarkedText("foreign", selectionRange: NSRange(location: 7, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            case "word":
                client.setSelection(NSRange(location: 0, length: 2)); client.typeText("가나")
                client.setSelection(NSRange(location: 3, length: 0))
            default:
                for _ in 0..<2 { precondition(!press("", keyCode: 123, controller: controller, client: client)); client.setSelection(NSRange(location: client.nativeSelection.location - 1, length: 0)) }
            }
            let text = client.documentText
            controller.drainReconversionTimers()
            precondition(client.documentText == text && client.insertTextCallCount == inserts, failure)
            precondition(localLearning() == nil, "cancelled/stale capture never learns")
            controller.simulatedSecureInputEnabled = false
        }
    }

    private static func testLocalRefusals() {
        for failure in ["word", "left", "right", "selection", "mark", "actual"] {
            let (client, controller) = localFixture(prefix: "😀 ", suffix: "tail")
            // Settle the ordinary boundary before introducing the hostile observation.
            precondition(!press("", keyCode: 124, controller: controller, client: client))
            switch failure {
            case "word": client.setSelection(NSRange(location: 3, length: 2)); client.typeText("가나")
            case "left": client.setSelection(NSRange(location: 2, length: 1)); client.typeText("!")
            case "right": client.setSelection(NSRange(location: 5, length: 1)); client.typeText("!")
            case "selection": client.setSelection(NSRange(location: 3, length: 1))
            case "mark": client.setMarkedText("foreign", selectionRange: NSRange(location: 7, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            default: client.setWrongActualRange(true)
            }
            if !["selection", "mark"].contains(failure) { client.setSelection(NSRange(location: 5, length: 0)) }
            let text = client.documentText, inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
            _ = explicitCycle(client, controller)
            controller.drainReconversionTimers()
            precondition(client.documentText == text && client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks, failure)
            precondition(localLearning() == nil)
        }
    }

    private static func testLocalDelayedReceiptAndRepeat() {
        let (client, controller) = localFixture()
        client.setIgnoreRangedInsertText(true)
        let inserts = client.insertTextCallCount
        precondition(explicitCycle(client, controller))
        precondition(client.documentText == "한글 " && client.insertTextCallCount == inserts + 1)
        precondition(localLearning() == nil)
        for _ in 0..<5 { precondition(explicitCycle(client, controller, repeating: true)) }
        precondition(client.insertTextCallCount == inserts + 1, "issued work rejects/coalesces fast repeats")
        // Model the host finally applying the already-issued insertion, not a second IMK edit.
        client.setSelection(NSRange(location: 0, length: 2)); client.typeText("gksrmf")
        controller.fireReconversionTimer()
        precondition(client.documentText == "gksrmf " && client.insertTextCallCount == inserts + 1)
        precondition((localLearning()?["once"] as? [String: String])?["gksrmf"] == "english")
        controller.drainReconversionTimers()
    }

    private static func testLocalForeignThenOldReceipt() {
        let (client, controller) = localFixture(keys: "g")
        let old = client.documentText
        var issued = ""
        client.setInsertTextCallback {
            issued = client.documentText
            onRead(client, number: 4) {
                client.setSelection(NSRange(location: 1, length: 1)); client.typeText("!")
                client.setSelection(NSRange(location: 1, length: 0))
                onRead(client, number: 1) {
                    client.setSelection(NSRange(location: 0, length: client.documentText.utf16.count)); client.typeText(old)
                    client.setSelection(NSRange(location: 2, length: 0))
                }
            }
        }
        precondition(explicitCycle(client, controller))
        client.setInsertTextCallback(nil)
        client.setReadCallback(nil)
        precondition(localLearning() == nil, "foreign first observation cannot be erased by later old echo")
        client.setSelection(NSRange(location: 0, length: client.documentText.utf16.count)); client.typeText(issued)
        controller.drainReconversionTimers()
        precondition(localLearning() == nil, "later issued result cannot resurrect cancelled receipt")
    }

    private static func testLocalReceiptOrdinaryInput() {
        for synchronous in [false, true] {
            let (client, controller) = localFixture()
            if synchronous {
                client.setInsertTextCallback {
                    // A nested ordinary event is forwarded, not silently consumed/dropped.
                    precondition(!press("x", keyCode: 0, controller: controller, client: client))
                    client.typeText("x")
                }
            } else { client.setIgnoreRangedInsertText(true) }
            precondition(explicitCycle(client, controller))
            client.setInsertTextCallback(nil)
            if !synchronous { precondition(press("d", keyCode: 0, controller: controller, client: client)) }
            let text = client.documentText, inserts = client.insertTextCallCount
            controller.drainReconversionTimers()
            precondition(client.documentText == text && client.insertTextCallCount == inserts)
            precondition(localLearning() == nil)
            if synchronous {
                precondition(client.documentText == "gksrmfx ")
                let marks = client.setMarkedTextCallCount
                precondition(press("d", keyCode: 0, controller: controller, client: client),
                             "ordinary input after synchronous native reentry must be consumed")
                precondition(client.setMarkedTextCallCount == marks + 1,
                             "ordinary input after synchronous native reentry must reach composition")
                expectRange(client.nativeMarkedRange, NSRange(location: 7, length: 1),
                            "ordinary input after synchronous native reentry must be reflected in the native mark")
                precondition(client.documentText != "gksrmfx " && client.documentText.hasPrefix("gksrmfx"),
                             "ordinary input after synchronous native reentry must be reflected in the document")
            }
        }
    }

    private static func testLocalFinalStringExternalMark() {
        // Second local observation: string and all three follow-up getters.
        for read in 23...26 { checkExternalMark(at: read) }
        for read in 25...26 {
            let (client, controller) = localFixture()
            let inserts = client.insertTextCallCount
            onRead(client, number: read) { client.setDocumentAccessSupported(false) }
            precondition(explicitCycle(client, controller))
            precondition(client.insertTextCallCount == inserts && client.documentText == "한글 ",
                         "access revoked during metadata reads must prevent replacement")
        }
    }

    private static func checkExternalMark(at read: Int) {
        let (client, controller) = localFixture()
        precondition(client.documentText == "한글 " && client.nativeSelection == NSRange(location: 3, length: 0))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        var injected = false
        onRead(client, number: read) {
            injected = true
            client.setMarkedText("한글", selectionRange: NSRange(location: 2, length: 0),
                                 replacementRange: NSRange(location: 0, length: 2))
        }
        _ = explicitCycle(client, controller)
        precondition(injected, "fixture must reach local observation getter \(read)")
        precondition(client.documentText == "한글 ",
                     "an external composition created during the final read must not be replaced")
        expectRange(client.nativeMarkedRange, NSRange(location: 0, length: 2),
                    "external native composition must remain active")
        expectRange(client.nativeSelection, NSRange(location: 2, length: 0),
                    "external composition caret must remain unchanged")
        precondition(client.insertTextCallCount == inserts,
                     "a composition changed during the final string read must refuse before insertText")
        precondition(client.setMarkedTextCallCount == marks + 1,
                     "only the fixture's external mark may be written")
        precondition(localLearning() == nil, "a refused external composition must not learn")
    }

    private static func testLeadingMarkerRetirement() {
        func removeLeadingMarker(_ client: RecordingClient) {
            let caret = client.nativeSelection.location
            client.setSelection(NSRange(location: 0, length: 1))
            client.typeText("")
            client.setSelection(NSRange(location: caret - 1, length: 0))
        }
        do {
            let (client, controller, reader) = axFixture(prefix: "\u{feff}")
            removeLeadingMarker(client)
            reader.available = false
            let marks = client.setMarkedTextCallCount
            precondition(press("d", keyCode: 0, controller: controller, client: client))
            precondition(client.setMarkedTextCallCount == marks + 1 && client.documentText.hasPrefix("한글 "),
                         "AX refusal after marker retirement must preserve the next key")
        }
        do {
            let (client, controller) = localFixture(prefix: "\u{feff}")
            client.setSelection(NSRange(location: 0, length: 4))
            client.typeText("가글 ")
            let marks = client.setMarkedTextCallCount
            let handled = press("d", keyCode: 0, controller: controller, client: client)
            precondition(!handled || client.setMarkedTextCallCount == marks + 1,
                         "a conflicting marker receipt must not swallow input")
            precondition(client.documentText.hasPrefix("가글 "))
        }
        for action in ["cycle", "left", "delete", "stale-delete"] {
            let (client, controller) = localFixture(prefix: "\u{feff}")
            removeLeadingMarker(client) // Observed host normalization after Space, not an IME edit.
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            if action == "delete" || action == "stale-delete" {
                precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
                precondition(client.documentText == "한글 ", "receipt retirement never deletes text")
                precondition(client.insertTextCallCount == inserts)
                if action == "delete" { hostBackspace(client) }
            } else if action == "left" {
                precondition(!press("", keyCode: 123, controller: controller, client: client))
                client.setSelection(NSRange(location: 2, length: 0))
            }
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            if action == "stale-delete" {
                precondition(client.documentText == "한글 " && client.insertTextCallCount == inserts,
                             "old word+Space/caret cannot acknowledge deletion or authorize a segment")
                precondition(localLearning() == nil)
                precondition(explicitCycle(client, controller))
                precondition(client.documentText == "한글 " && client.insertTextCallCount == inserts)
            } else {
                precondition(client.documentText == "gksrmf" + (action == "delete" ? "" : " "))
                expectRange(client.nativeSelection, NSRange(location: 6, length: 0), "retired marker keeps actual word coordinates")
                precondition(client.insertTextCallCount == inserts + 1)
                precondition(explicitCycle(client, controller))
                controller.drainReconversionTimers()
                precondition(client.documentText == "한글" + (action == "delete" ? "" : " "))
            }
            precondition(client.setMarkedTextCallCount == marks)
        }
        do {
            let (client, controller) = localFixture(prefix: " ")
            removeLeadingMarker(client) // A removed ordinary prefix is not the observed FEFF transition.
            let inserts = client.insertTextCallCount
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == "한글 " && client.insertTextCallCount == inserts)
            precondition(localLearning() == nil)
        }
        do {
            let (client, controller) = localFixture(prefix: "\u{feff}")
            removeLeadingMarker(client)
            let inserts = client.insertTextCallCount, reads = client.stringFromRangeReadCount
            var foreign = false
            func observe() {
                if client.stringFromRangeReadCount == reads + 1 && !foreign {
                    foreign = true
                    client.setSelection(NSRange(location: 0, length: 1)); client.typeText("X")
                    client.setSelection(NSRange(location: 3, length: 0))
                } else if client.stringFromRangeReadCount >= reads + 2 {
                    client.setSelection(NSRange(location: 0, length: client.documentText.utf16.count))
                    client.typeText("한글 ")
                }
                client.setReadCallback { observe() }
            }
            client.setReadCallback { observe() }
            precondition(explicitCycle(client, controller))
            client.setReadCallback(nil)
            precondition(foreign, "must expose a foreign positive marker-retirement read")
            client.setSelection(NSRange(location: 0, length: client.documentText.utf16.count)); client.typeText("한글 ")
            controller.drainReconversionTimers()
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == "한글 " && client.insertTextCallCount == inserts)
            precondition(localLearning() == nil, "matching old echo cannot revive rejected marker authority")
        }
        do {
            let (client, controller) = localFixture(prefix: "\u{feff}")
            removeLeadingMarker(client)
            let inserts = client.insertTextCallCount
            var interrupted = false
            client.setReadCallback {
                interrupted = true
                precondition(!press("x", keyCode: 0, controller: controller, client: client))
                client.typeText("x")
            }
            precondition(explicitCycle(client, controller))
            client.setReadCallback(nil)
            controller.drainReconversionTimers()
            precondition(interrupted && client.documentText == "한글 x" && client.insertTextCallCount == inserts)
            precondition(localLearning() == nil)
            precondition(press("g", keyCode: 0, controller: controller, client: client), "interruption cannot strand a busy receipt")
        }
    }

    private static func testLocalDelimiterContinuation() {
        for deleting in [false, true] {
            let (client, controller) = localFixture(prefix: "\u{feff}")
            let marks = client.setMarkedTextCallCount
            if deleting {
                precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
                hostBackspace(client)
            } else {
                precondition(!press("", keyCode: 123, controller: controller, client: client))
                client.setSelection(NSRange(location: 3, length: 0))
            }
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == "\u{feff}gksrmf" + (deleting ? "" : " "),
                         "leading native marker remains an exact witness, not part of the replaced word")
            precondition(client.setMarkedTextCallCount == marks)
        }
        for delayed in [false, true] {
            for queued in [false, true] {
                for (keys, word, alternative, suffix) in [
                    ("gksrmf", "한글", "gksrmf", "tail🚀"),
                    ("hello", "hello", "ㅗ디ㅣㅐ", "🚀tail"),
                    ("dkssud", "안녕", "dkssud", "")
                ] {
                    let prefix = "앞😀 "
                    let (client, controller) = localFixture(keys: keys, prefix: prefix, suffix: suffix, delayed: delayed)
                    let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                    precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
                    precondition(client.documentText == prefix + word + " " + suffix,
                                 "preflight never deletes natively or resumes marked composition")
                    precondition(client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks)
                    hostBackspace(client)
                    precondition(client.documentText == prefix + word + suffix)
                    if queued { precondition(explicitCycle(client, controller)) }
                    else { controller.drainReconversionTimers(); precondition(explicitCycle(client, controller)) }
                    controller.drainReconversionTimers()
                    precondition(client.documentText == prefix + alternative + suffix)
                    precondition(client.insertTextCallCount == inserts + 1 && client.setMarkedTextCallCount == marks,
                                 "exactly one word-only insertion; original Backspace was host-owned")
                    expectRange(client.nativeSelection,
                                NSRange(location: prefix.utf16.count + alternative.utf16.count, length: 0),
                                "segment receipt keeps actual document caret")
                    precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
                    let learned = localLearning()
                    for _ in 0..<6 { precondition(explicitCycle(client, controller)) }
                    precondition(localLearning() == learned, "segment uses one learning example per original occurrence")
                    precondition(client.documentText == prefix + alternative + suffix)
                }
            }
        }
        do {
            let (client, controller) = localFixture(suffix: "tail")
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            precondition(explicitCycle(client, controller))
            controller.fireReconversionTimer() // Old echo is not a positive deletion receipt.
            precondition(client.documentText == "한글 tail" && client.insertTextCallCount == inserts)
            hostBackspace(client)
            controller.drainReconversionTimers() // The bounded 200ms receipt now proves deletion.
            precondition(client.documentText == "gksrmftail" && client.insertTextCallCount == inserts + 1)
            precondition(client.setMarkedTextCallCount == marks)
        }
        // Lack of a settled or synchronously readable issued word+Space is not permission
        // to resurrect it after the host deletes. Refusal still reserves the explicit chord.
        let (client, controller) = localFixture(delayed: true)
        client.setPartialDocumentReads(true)
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
        hostBackspace(client)
        client.setPartialDocumentReads(false)
        let text = client.documentText, inserts = client.insertTextCallCount
        precondition(explicitCycle(client, controller))
        controller.drainReconversionTimers()
        precondition(client.documentText == text && client.insertTextCallCount == inserts)
        precondition(localLearning() == nil)
    }

    private static func testAXDelimiterStaleNative() {
        let (client, controller) = localFixture { client, controller in
            controller.committedTextReader = RecordingCommittedTextReader(client)
        }
        controller.drainReconversionTimers()
        let oldText = client.documentText, oldCaret = client.nativeSelection
        precondition(oldText == "한글 " && oldCaret == NSRange(location: 3, length: 0))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client),
                     "the original plain Backspace must be forwarded once")
        precondition(client.documentText == oldText && client.insertTextCallCount == inserts &&
                     client.setMarkedTextCallCount == marks, "delimiter preflight cannot mutate the host")
        precondition(controller.reconversionTimers.first?.0 == 0.050)
        client.setReadbackText(oldText, selection: oldCaret)
        hostBackspace(client)
        precondition(client.documentText == "한글" && client.nativeSelection == NSRange(location: 2, length: 0))
        precondition(client.selectedRange() == oldCaret, "IMK selection remains stale after actual host deletion")
        var actual = NSRange(location: NSNotFound, length: NSNotFound)
        let oldRange = NSRange(location: 0, length: oldText.utf16.count)
        precondition(client.string(from: oldRange, actualRange: &actual) == oldText && actual == oldRange,
                     "IMK text remains frozen at word plus Space")
        precondition(controller.committedTextReader?.selectedRange() == NSRange(location: 2, length: 0) &&
                     controller.committedTextReader?.string(in: NSRange(location: 0, length: 2)) == "한글",
                     "the independent committed reader observes actual host text/caret, not frozen IMK echoes")
        precondition(explicitCycle(client, controller), "queue explicit intent while deletion receipt is pending")
        controller.drainReconversionTimers()
        precondition(client.documentText == "gksrmf",
                     "independent committed readback must authorize the successful word-only replacement")
        precondition(client.insertTextCallCount == inserts + 1 && client.setMarkedTextCallCount == marks,
                     "exactly one committed insertText, no marked-text reopen and no extra Space")
        expectRange(client.nativeSelection, NSRange(location: 6, length: 0), "replacement ends at the real word caret")
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
    }

    private static func axFixture(keys: String = "gksrmf", prefix: String = "", suffix: String = "",
                                  delayed: Bool = false,
                                  delimiter: String = " ") -> (RecordingClient, TestTacitController, RecordingCommittedTextReader) {
        var reader: RecordingCommittedTextReader!
        let (client, controller) = localFixture(keys: keys, prefix: prefix, suffix: suffix, delayed: delayed,
                                                delimiter: delimiter) { client, controller in
            reader = RecordingCommittedTextReader(client)
            controller.committedTextReader = reader
        }
        precondition(controller.capturedReaderBundles == ["org.tacit.tests.client"],
                     "capture uses the original full native bundle once, before original marking")
        precondition(reader.selectionReads == 0 && reader.stringReads == 0,
                     "first-mark capture is metadata-only; no committed AX text or caret reads")
        return (client, controller, reader)
    }

    private static func testAXNavigationStaleNative() {
        for delayed in [false, true] {
            for settled in [false, true] {
                let prefix = "앞😀 ", suffix = "뒤🚀tail"
                let (client, controller, _) = axFixture(prefix: prefix, suffix: suffix, delayed: delayed)
                if settled { controller.drainReconversionTimers() }
                let text = client.documentText, caret = client.nativeSelection
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                precondition(!press("", keyCode: 123, controller: controller, client: client),
                             "both ordinary and delayed-capture Left branches forward the original event")
                client.setReadbackText(text, selection: caret)
                client.setSelection(NSRange(location: caret.location - 1, length: 0))
                precondition(client.selectedRange() == caret)
                precondition(explicitCycle(client, controller))
                controller.drainReconversionTimers()
                precondition(client.documentText == prefix + "gksrmf " + suffix)
                precondition(client.insertTextCallCount == inserts + 1 && client.setMarkedTextCallCount == marks)
                precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
                expectRange(client.nativeSelection, NSRange(location: prefix.utf16.count + 6, length: 0), "AX Left caret")
                let learned = localLearning()
                for _ in 0..<4 { precondition(explicitCycle(client, controller)) }
                precondition(client.documentText == prefix + "gksrmf " + suffix && localLearning() == learned,
                             "each acknowledged bound word length supports later cycles without repeated learning")
            }
        }
    }

    private static func testAXBoundHeldCycle() {
        let (client, controller, _) = axFixture()
        let text = client.documentText, caret = client.nativeSelection
        let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
        precondition(!press("", keyCode: 123, controller: controller, client: client))
        client.setReadbackText(text, selection: caret)
        client.setSelection(NSRange(location: 2, length: 0))
        heldShift(controller, client)
        controller.drainReconversionTimers()
        precondition(client.documentText == "gksrmf " && client.insertTextCallCount == inserts + 1,
                     "an active bound occurrence routes both Cycle entry points to committed local replacement")
        precondition(client.setMarkedTextCallCount == marks && RecentRange.isAbsentMark(client.nativeMarkedRange))
    }

    private static func testAXDelimiterVariants() {
        for (prefix, suffix, retire) in [("", "", false), ("😀 ", "🚀tail", false),
                                         ("\u{feff}", "尾🚀", false), ("\u{feff}", "🚀tail", true)] {
            for queued in [false, true] {
                let (client, controller, _) = axFixture(prefix: prefix, suffix: suffix)
                if retire {
                    let caret = client.nativeSelection.location
                    client.setSelection(NSRange(location: 0, length: 1)); client.typeText("")
                    client.setSelection(NSRange(location: caret - 1, length: 0))
                }
                let actualPrefix = retire ? "" : prefix
                let oldText = client.documentText, oldCaret = client.nativeSelection
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
                client.setReadbackText(oldText, selection: oldCaret)
                hostBackspace(client)
                if queued { precondition(explicitCycle(client, controller)) }
                controller.drainReconversionTimers()
                if !queued { precondition(explicitCycle(client, controller)); controller.drainReconversionTimers() }
                precondition(client.documentText == actualPrefix + "gksrmf" + suffix,
                             "only the original native word is replaced; FEFF/surrogate suffix witnesses survive")
                precondition(client.insertTextCallCount == inserts + 1 && client.setMarkedTextCallCount == marks)
                precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
                let learned = localLearning()
                for _ in 0..<4 { precondition(explicitCycle(client, controller)) }
                precondition(client.documentText == actualPrefix + "gksrmf" + suffix && localLearning() == learned)
            }
        }
    }

    private static func testAXCommaContinuesOrdinary() {
        let (client, controller, _) = axFixture(delimiter: ",")
        precondition(client.documentText == "한글," && client.nativeSelection == NSRange(location: 3, length: 0))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        precondition(press("d", keyCode: 0, controller: controller, client: client),
                     "ordinary input after an unsupported AX delimiter must still be consumed")
        precondition(client.setMarkedTextCallCount == marks + 1,
                     "the letter after the comma must compose through the ordinary path")
        precondition(client.documentText != "한글," && client.documentText.hasPrefix("한글,"),
                     "composition after the comma must extend the committed delimiter")
        expectRange(client.nativeMarkedRange, NSRange(location: 3, length: 1),
                    "the letter after the comma must be marked after the delimiter")
        precondition(client.insertTextCallCount == inserts,
                     "starting composition after the comma must not overwrite committed text")
    }

    private static func testEscapeToAppAXConsecutiveEsc() {
        let data = ProcessInfo.processInfo.environment["TACIT_HOME"]!
        let policy = URL(fileURLWithPath: data).appendingPathComponent("apps.json")
        precondition(!FileManager.default.fileExists(atPath: policy.path))
        try! Data("{\"client\":{\"escapeToApp\":true}}".utf8).write(to: policy)
        defer { try! FileManager.default.removeItem(at: policy) }
        let (client, controller, _) = axFixture()
        precondition(client.documentText == "한글 " && client.nativeSelection == NSRange(location: 3, length: 0))
        let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
        let learning = localLearning()
        precondition(!press("\u{1b}", keyCode: 53, controller: controller, client: client),
                     "escapeToApp must pass the first Esc even with an AX binding")
        precondition(!press("\u{1b}", keyCode: 53, controller: controller, client: client),
                     "escapeToApp must keep passing following Esc after the first refusal")
        precondition(client.documentText == "한글 " && client.nativeSelection == NSRange(location: 3, length: 0),
                     "app-owned Esc must not edit text or move the caret")
        precondition(RecentRange.isAbsentMark(client.nativeMarkedRange), "app-owned Esc must not create a mark")
        precondition(client.setMarkedTextCallCount == marks && client.insertTextCallCount == inserts,
                     "app-owned Esc must not write or reopen composition")
        precondition(localLearning() == learning, "app-owned Esc must not learn")
    }

    private static func testAXBoundRefusals() {
        for failure in ["focus/identity", "nil text", "foreign text", "selection", "secure", "mark", "access"] {
            let (client, controller, reader) = axFixture()
            let text = client.documentText, caret = client.nativeSelection
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            client.setReadbackText(text, selection: caret)
            hostBackspace(client)
            precondition(explicitCycle(client, controller))
            switch failure {
            case "focus/identity": reader.available = false
            case "nil text": reader.textAvailable = false
            case "foreign text": reader.snapshotText = "다름" // same length, positive foreign observation
            case "selection": reader.snapshotSelection = NSRange(location: 0, length: 1)
            case "secure": controller.simulatedSecureInputEnabled = true
            case "mark": client.setMarkedText("x", selectionRange: NSRange(location: 1, length: 0),
                                                replacementRange: NSRange(location: 2, length: 0))
            default: client.setDocumentAccessSupported(false)
            }
            controller.drainReconversionTimers()
            precondition(client.insertTextCallCount == inserts, failure)
            precondition(localLearning() == nil, "failed AX receipt must not learn")
            // Even a later real native success cannot restore retired occurrence authority.
            reader.available = true; reader.textAvailable = true
            reader.snapshotText = nil; reader.snapshotSelection = nil
            controller.simulatedSecureInputEnabled = false
            client.setDocumentAccessSupported(true)
            if failure == "mark" { client.typeText("") }
            client.setReadbackText(nil, selection: NSRange(location: 0, length: 0))
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == "한글" && client.insertTextCallCount == inserts, failure)
            precondition(client.setMarkedTextCallCount == marks + (failure == "mark" ? 1 : 0))
        }
    }

    private static func testAXBindingRefusals() {
        for read in [1, 2] {
            let (client, controller) = localFixture()
            let newer = RecordingClient(text: "")
            controller.captureReaderCallback = {
                onRead(client, number: read) {
                    controller.activateServer(newer)
                    precondition(press("g", keyCode: 0, controller: controller, client: newer))
                }
            }
            precondition(!press("d", keyCode: 0, controller: controller, client: client),
                         "superseded nil-reader observation must forward unissued input")
            precondition(client.documentText == "한글 " && newer.nativeMarkedRange.length == 1)
        }
        for mode in ["foreign", "access", "nil reader"] {
            let (client, controller) = localFixture()
            let inject = {
                client.setMarkedText("한글", selectionRange: NSRange(location: 2, length: 0),
                                     replacementRange: NSRange(location: 0, length: 2))
                if mode == "access" { client.setDocumentAccessSupported(false) }
            }
            if mode == "nil reader" { controller.captureReaderCallback = inject }
            else { onRead(client, number: 13, inject) }
            precondition(!press("d", keyCode: 0, controller: controller, client: client), mode)
            precondition(client.documentText == "한글 " && client.nativeMarkedRange == NSRange(location: 0, length: 2))
            client.setDocumentAccessSupported(true)
            client.insertText("한글", replacementRange: NSRange(location: 0, length: 2))
            client.setSelection(NSRange(location: 3, length: 0))
            let count = controller.capturedReaderBundles.count
            precondition(press("g", keyCode: 0, controller: controller, client: client))
            precondition(controller.capturedReaderBundles.count == count + 1, "same-session AX recapture: \(mode)")
        }
        // Boundary, ordinary context, then first marked-text operation.
        for read in [7, 9, 13, 15] {
            let (client, controller) = localFixture()
            onRead(client, number: read) {
                client.setMarkedText("한글", selectionRange: NSRange(location: 2, length: 0),
                                     replacementRange: NSRange(location: 0, length: 2))
            }
            precondition(!press("d", keyCode: 0, controller: controller, client: client),
                         "native boundary must not overwrite external composition")
            precondition(client.documentText == "한글 " && client.nativeMarkedRange == NSRange(location: 0, length: 2))
        }
        do {
            let (client, controller, reader) = axFixture()
            reader.readCallback = {
                client.setMarkedText("한글", selectionRange: NSRange(location: 2, length: 0),
                                     replacementRange: NSRange(location: 0, length: 2))
            }
            precondition(!press("d", keyCode: 0, controller: controller, client: client),
                         "external composition during binding owns the key")
            precondition(client.documentText == "한글 " && client.nativeMarkedRange == NSRange(location: 0, length: 2))
        }
        for failure in ["positive disagreement", "nil", "optional loses focus", "unknown suffix"] {
            let (client, controller, reader) = axFixture(suffix: "tail")
            let text = client.documentText, marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            switch failure {
            case "positive disagreement": reader.snapshotText = "다름 tail"
            case "nil": reader.available = false
            case "optional loses focus":
                func onString(_ range: NSRange) {
                    if range.length > 3 { reader.available = false }
                    else { reader.stringCallback = onString }
                }
                reader.stringCallback = onString
            default: reader.maximumReadLength = 3
            }
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            if failure == "unknown suffix" {
                // Wider AX reads are unavailable but the exact baseline remains validated.
                reader.maximumReadLength = nil
                hostBackspace(client)
                precondition(explicitCycle(client, controller))
                controller.drainReconversionTimers()
                precondition(client.documentText == "gksrmftail" && client.insertTextCallCount == inserts + 1)
            } else {
                reader.available = true; reader.snapshotText = nil; reader.stringCallback = nil
                precondition(explicitCycle(client, controller))
                controller.drainReconversionTimers()
                precondition(client.documentText == text && client.insertTextCallCount == inserts,
                             "prebinding failures cannot silently use native historical/adjacent fallback")
                precondition(localLearning() == nil)
            }
            precondition(client.setMarkedTextCallCount == marks)
        }
    }

    private static func testAXAckLearning() {
        let (client, controller, reader) = axFixture(keys: "hello")
        precondition(!press("", keyCode: 123, controller: controller, client: client))
        client.setSelection(NSRange(location: 5, length: 0))
        let oldText = client.documentText, oldCaret = client.nativeSelection
        let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
        // Keep AX fresh through preflight, then retain a SUCCESSFUL old-compatible echo
        // after the actual native insertion. Equal-length variants keep the same window.
        client.setInsertTextCallback {
            reader.snapshotText = oldText
            reader.snapshotSelection = oldCaret
        }
        precondition(explicitCycle(client, controller))
        client.setInsertTextCallback(nil)
        precondition(client.documentText == "ㅗ디ㅣㅐ " && client.insertTextCallCount == inserts + 1)
        precondition(localLearning() == nil, "issued write is not acknowledged learning")
        for _ in 0..<3 { precondition(explicitCycle(client, controller, repeating: true)) }
        precondition(client.insertTextCallCount == inserts + 1, "coalesce while old-compatible AX success settles")
        reader.snapshotText = nil; reader.snapshotSelection = nil
        controller.drainReconversionTimers()
        precondition(localLearning() != nil, "learning starts only after exact committed AX acknowledgment")
        precondition(client.insertTextCallCount == inserts + 1 && client.setMarkedTextCallCount == marks)
    }

    private static func testAXAckRefusals() {
        for failure in ["nil", "foreign", "focus/identity", "final native callback"] {
            let (client, controller, reader) = axFixture(keys: "hello")
            precondition(!press("", keyCode: 123, controller: controller, client: client))
            client.setSelection(NSRange(location: 5, length: 0))
            let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
            var finalCallbackRan = false
            client.setInsertTextCallback {
                switch failure {
                case "nil": reader.textAvailable = false
                case "foreign": reader.snapshotText = "xxxxx "
                case "final native callback":
                    onRead(client, number: 8) { finalCallbackRan = true; reader.available = false }
                default: reader.available = false
                }
            }
            precondition(explicitCycle(client, controller))
            client.setInsertTextCallback(nil)
            precondition(client.documentText == "ㅗ디ㅣㅐ " && client.insertTextCallCount == inserts + 1)
            precondition(failure != "final native callback" || finalCallbackRan,
                         "the final acknowledgment capability callback must actually lose the original AX field")
            precondition(localLearning() == nil, "issued-but-unacknowledged AX replacement cannot learn")
            reader.textAvailable = true; reader.available = true; reader.snapshotText = nil
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == "ㅗ디ㅣㅐ " && client.insertTextCallCount == inserts + 1,
                         "later native/AX success cannot revive a failed acknowledgment")
            precondition(client.setMarkedTextCallCount == marks && localLearning() == nil)
        }
    }

    private static func testAXUnboundOlderHistory() {
        let (client, controller, _) = axFixture()
        // Keep two controller-owned committed occurrences, then leave native protocol
        // selection/text at the newest while the actual field caret visits the older one.
        for key in "hello" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        precondition(!press(" ", keyCode: 49, controller: controller, client: client))
        client.typeText(" ")
        let original = client.documentText, caret = client.nativeSelection
        let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
        client.setReadbackText(original, selection: caret)
        client.setSelection(NSRange(location: 2, length: 0))
        precondition(explicitCycle(client, controller))
        controller.drainReconversionTimers()
        client.setReadbackText(nil, selection: NSRange(location: 0, length: 0))
        precondition(explicitCycle(client, controller))
        precondition(client.documentText == original && client.insertTextCallCount == inserts,
                     "unbound positive AX/native disagreement cannot select either retained occurrence by stale native caret")
        precondition(client.setMarkedTextCallCount == marks && localLearning() == nil)
    }

    private static func testAXExpiryAndSecondBackspace() {
        for failure in ["expiry", "second Backspace", "foreign then old", "nil then old"] {
            let (client, controller, reader) = axFixture()
            let oldText = client.documentText, oldCaret = client.nativeSelection
            let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            precondition(explicitCycle(client, controller))
            if failure == "expiry" {
                // Valid old-compatible successes may retry, but never authorize deletion.
                reader.snapshotText = oldText; reader.snapshotSelection = oldCaret
            } else {
                hostBackspace(client)
                if failure == "second Backspace" {
                    precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
                    hostBackspace(client)
                } else if failure == "foreign then old" {
                    reader.snapshotText = "다름"
                } else { reader.textAvailable = false }
            }
            controller.drainReconversionTimers()
            reader.snapshotText = nil; reader.snapshotSelection = nil; reader.textAvailable = true
            client.setReadbackText(nil, selection: NSRange(location: 0, length: 0))
            let actual = client.documentText
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == actual && client.insertTextCallCount == inserts, failure)
            precondition(client.setMarkedTextCallCount == marks && localLearning() == nil)
        }
    }

    private static func testAXReentrancy() {
        for mutation in ["focus", "text"] {
            let (client, controller, reader) = axFixture()
            let text = client.documentText, caret = client.nativeSelection
            let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
            precondition(!press("", keyCode: 123, controller: controller, client: client))
            client.setReadbackText(text, selection: caret)
            client.setSelection(NSRange(location: caret.location - 1, length: 0))
            var finalNativeCallbackRan = false
            onRead(client, number: 8) {
                finalNativeCallbackRan = true
                if mutation == "focus" {
                    reader.available = false
                } else {
                    client.setSelection(NSRange(location: 0, length: client.documentText.utf16.count))
                    client.typeText("다름 ")
                    client.setSelection(NSRange(location: caret.location - 1, length: 0))
                }
            }
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(finalNativeCallbackRan, "the final native access callback must actually inject the mutation")
            let expectedText = mutation == "focus" ? text : "다름 "
            precondition(client.documentText == expectedText && client.insertTextCallCount == inserts,
                         "native callbacks after the AX read cannot authorize a stale field/text write")
            reader.available = true
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == expectedText && client.insertTextCallCount == inserts &&
                         client.setMarkedTextCallCount == marks && localLearning() == nil,
                         "a later matching field cannot revive the retired AX or adjacent authority")
        }
        do {
            let client = RecordingClient(text: ""), newer = RecordingClient(text: "")
            let controller = makeController(client)
            controller.committedTextReader = RecordingCommittedTextReader(client)
            controller.activateServer(client)
            var newerTextAfterCallback = ""
            controller.captureReaderCallback = {
                controller.committedTextReader = nil
                controller.activateServer(newer)
                precondition(press("g", keyCode: 0, controller: controller, client: newer))
                newerTextAfterCallback = newer.documentText
            }
            precondition(press("g", keyCode: 0, controller: controller, client: client))
            precondition(client.setMarkedTextCallCount == 0 && client.insertTextCallCount == 0,
                         "superseded factory cannot proceed into original marking")
            precondition(!newerTextAfterCallback.isEmpty && newer.documentText == newerTextAfterCallback &&
                         newer.setMarkedTextCallCount == 1, "outer factory preserves the new generation's actual reading")
        }
        do {
            let (client, controller, reader) = axFixture()
            let inserts = client.insertTextCallCount
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            precondition(explicitCycle(client, controller))
            let newer = RecordingClient(text: "")
            var newerTextAfterCallback = ""
            reader.readCallback = {
                controller.committedTextReader = nil
                controller.activateServer(newer)
                precondition(press("g", keyCode: 0, controller: controller, client: newer))
                newerTextAfterCallback = newer.documentText
            }
            controller.drainReconversionTimers()
            precondition(client.documentText == "한글" && client.insertTextCallCount == inserts)
            precondition(!newerTextAfterCallback.isEmpty && newer.documentText == newerTextAfterCallback &&
                         newer.setMarkedTextCallCount == 1,
                         "stale AX settlement cleanup preserves a newer generation's mark")
        }
        do {
            let (client, controller, reader) = axFixture()
            let inserts = client.insertTextCallCount
            reader.readCallback = {
                precondition(!press("x", keyCode: 0, controller: controller, client: client))
                client.typeText("x")
            }
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            controller.drainReconversionTimers()
            precondition(explicitCycle(client, controller))
            precondition(client.documentText == "한글 x" && client.insertTextCallCount == inserts,
                         "same-owner native dispatch during binding permanently retires the outer proof")
        }
    }

    private static func testLocalDelimiterStaleSnapshot() {
        for retireLeadingMarker in [false, true] {
            let (client, controller) = localFixture(prefix: retireLeadingMarker ? "\u{feff}" : "")
            controller.drainReconversionTimers()
            if retireLeadingMarker {
                let caret = client.nativeSelection.location
                client.setSelection(NSRange(location: 0, length: 1))
                client.typeText("") // Host normalization; Backspace preflight must validate retirement.
                client.setSelection(NSRange(location: caret - 1, length: 0))
            }
            let oldText = client.documentText, oldCaret = client.nativeSelection
            precondition(oldText == "한글 " && oldCaret == NSRange(location: 3, length: 0))
            let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            precondition(client.documentText == oldText && client.nativeSelection == oldCaret,
                         "preflight forwards the original Backspace without editing")
            precondition(controller.reconversionTimers.first?.0 == 0.050,
                         "validated preflight must arm a delimiter receipt, including retired-marker origin0")

            client.setReadbackText(oldText, selection: oldCaret)
            hostBackspace(client)
            let deletedText = "한글", deletedCaret = NSRange(location: 2, length: 0)
            precondition(client.documentText == deletedText,
                         "the host really deleted Space; this is not the omitted-deletion stale case")
            expectRange(client.nativeSelection, deletedCaret, "actual caret moves despite stale protocol selection")
            let oldRange = NSRange(location: 0, length: oldText.utf16.count)
            func expectStaleReadback() {
                expectRange(client.selectedRange(), oldCaret, "protocol caret remains pre-delete")
                var actual = NSRange(location: NSNotFound, length: NSNotFound)
                precondition(client.string(from: oldRange, actualRange: &actual) == oldText)
                expectRange(actual, oldRange, "substring range is bounded by frozen text, not the shorter document")
                precondition(client.attributedSubstring(from: oldRange)?.string == oldText)
            }
            func expectRefusal() {
                precondition(client.documentText == deletedText && client.nativeSelection == deletedCaret)
                precondition(client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks,
                             "stale evidence cannot authorize native replacement or a new mark")
                precondition(RecentRange.isAbsentMark(client.nativeMarkedRange))
                precondition(localLearning() == nil, "unacknowledged deletion never learns")
            }
            expectStaleReadback()
            precondition(explicitCycle(client, controller), "explicit intent queues while deletion proof is pending")
            let reads = client.selectionReadCount
            controller.fireReconversionTimer() // A stale caret can refuse the bounded text read itself.
            precondition(client.selectionReadCount > reads)
            expectStaleReadback()
            expectRefusal()
            precondition(controller.reconversionTimers.first?.0 == 0.150)
            let retryReads = client.selectionReadCount
            controller.drainReconversionTimers() // The final attempt is at 200ms total; authority expires.
            precondition(client.selectionReadCount > retryReads && controller.reconversionTimers.isEmpty)
            expectStaleReadback()
            expectRefusal()

            client.setReadbackText(nil, selection: oldCaret)
            expectRange(client.selectedRange(), deletedCaret, "clearing the override exposes the actual caret")
            let deletedRange = NSRange(location: 0, length: deletedText.utf16.count)
            var actual = NSRange(location: NSNotFound, length: NSNotFound)
            precondition(client.string(from: deletedRange, actualRange: &actual) == deletedText)
            expectRange(actual, deletedRange, "fresh protocol read exposes actual deletion after expiry")
            precondition(client.string(from: oldRange, actualRange: &actual) == nil)
            expectRange(actual, NSRange(location: NSNotFound, length: NSNotFound), "cleared snapshot restores real bounds")
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            expectRefusal() // Fresh evidence cannot revive the expired ticket or insert a literal Space.
            precondition(press("g", keyCode: 0, controller: controller, client: client),
                         "expired deletion authority must not strand ordinary input")
            precondition(client.documentText == deletedText + "ㅎ")
            expectMark(client, at: deletedText.utf16.count, text: "ㅎ", "ordinary composition starts at actual caret")
        }
    }

    private static func testLocalDelimiterRefusals() {
        for failure in ["prefix", "word", "caret", "selection", "mark", "actual", "repeat"] {
            let (client, controller) = localFixture(prefix: "😀 ", suffix: "tail")
            let caret = client.nativeSelection
            switch failure {
            case "prefix":
                client.setSelection(NSRange(location: 2, length: 1)); client.typeText("!"); client.setSelection(caret)
            case "word":
                client.setSelection(NSRange(location: 3, length: 2)); client.typeText("한굴"); client.setSelection(caret)
            case "caret": client.setSelection(NSRange(location: caret.location - 1, length: 0))
            case "selection": client.setSelection(NSRange(location: caret.location - 1, length: 1))
            case "mark":
                client.setSelection(NSRange(location: 3, length: 2))
                client.setMarkedText("한글", selectionRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 3, length: 2))
            case "actual": client.setWrongActualRange(true)
            default: break
            }
            let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client, repeating: failure == "repeat"))
            precondition(client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks)
            hostBackspace(client)
            client.setWrongActualRange(false)
            let text = client.documentText
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == text && client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks, failure)
            precondition(localLearning() == nil)
        }
    }

    private static func testLocalDelimiterInterruptions() {
        for failure in ["prefix", "word", "right", "caret", "selection", "mark", "focus", "refocus", "secure", "reentrant", "ordinary"] {
            let (client, controller) = localFixture(prefix: "😀 ", suffix: "tail")
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            precondition(explicitCycle(client, controller)) // Intent waits for deletion receipt.
            let caret = client.nativeSelection
            let other = RecordingClient(text: "other")
            switch failure {
            case "prefix":
                client.setSelection(NSRange(location: 2, length: 1)); client.typeText("!"); client.setSelection(caret)
            case "word":
                client.setSelection(NSRange(location: 3, length: 2)); client.typeText("한굴"); client.setSelection(caret)
            case "right":
                client.setSelection(NSRange(location: caret.location, length: 1)); client.typeText("x"); client.setSelection(caret)
            case "caret": client.setSelection(NSRange(location: caret.location - 1, length: 0))
            case "selection": client.setSelection(NSRange(location: caret.location - 1, length: 1))
            case "mark":
                client.setMarkedText("x", selectionRange: NSRange(location: 1, length: 0), replacementRange: caret)
            case "focus": controller.activateServer(other)
            case "refocus": controller.activateServer(other); controller.activateServer(client)
            case "secure": controller.simulatedSecureInputEnabled = true
            case "reentrant":
                client.setReadCallback {
                    precondition(!press("x", keyCode: 0, controller: controller, client: client))
                    client.typeText("x")
                }
            case "ordinary":
                precondition(press("d", keyCode: 0, controller: controller, client: client))
            default: preconditionFailure("unknown case")
            }
            let text = client.documentText, inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
            controller.drainReconversionTimers()
            client.setReadCallback(nil)
            controller.simulatedSecureInputEnabled = false
            precondition(client.documentText == (failure == "reentrant" ? "😀 한글xtail" : text), failure)
            precondition(client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks, failure)
            precondition(localLearning() == nil, "interrupted segment must never learn")
            precondition(other.documentText == "other" && other.insertTextCallCount == 0 && other.setMarkedTextCallCount == 0)
        }
    }

    private static func testLocalDelimiterSecondBackspace() {
        for settled in [false, true] {
            let (client, controller) = localFixture(prefix: "😀 ", suffix: "tail")
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            if settled { controller.drainReconversionTimers() }
            else { precondition(explicitCycle(client, controller)) }
            let inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            precondition(client.documentText == "😀 한tail", "second original Backspace deletes a real word character")
            controller.drainReconversionTimers()
            precondition(explicitCycle(client, controller))
            controller.drainReconversionTimers()
            precondition(client.documentText == "😀 한tail" && client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks)
            precondition(localLearning() == nil)
        }
    }

    private static func testExplicitNoDocumentAccess() {
        let client = RecordingClient(text: "")
        client.setDocumentAccessSupported(false)
        let controller = makeController(client)
        controller.activateServer(client)
        precondition(explicitCycle(client, controller), "no-access idle still reserves recognized enabled command")
        precondition(client.documentText.isEmpty && client.insertTextCallCount == 0 && client.setMarkedTextCallCount == 0)
        for key in "gksrmf" { precondition(press(String(key), keyCode: 0, controller: controller, client: client)) }
        precondition(explicitCycle(client, controller), "history disabled does not disable current composition cycle")
        precondition(client.documentText == "gksrmf")
        precondition(press(" ", keyCode: 49, controller: controller, client: client, modifiers: .option))
        let text = client.documentText, inserts = client.insertTextCallCount, marks = client.setMarkedTextCallCount
        precondition(!explicitCycle(client, controller), "paused no-access command passes through")
        precondition(client.documentText == text && client.insertTextCallCount == inserts && client.setMarkedTextCallCount == marks)
    }

    private static func testDelimiterIdleCommit() {
        for delayed in [false, true] {
            for phase in ["space", "preflight", "pending", "receipt", "insert"] {
                let (client, controller) = localFixture(delayed: delayed)
                let marks = client.setMarkedTextCallCount, inserts = client.insertTextCallCount
                if phase == "space" { controller.commitComposition(client) }
                if phase == "preflight" { client.setReadCallback { controller.commitComposition(client) } }
                precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
                hostBackspace(client)
                if phase == "pending" { controller.commitComposition(client) }
                if phase == "receipt" { client.setReadCallback { controller.commitComposition(client) } }
                if phase == "insert" { client.setInsertTextCallback { controller.commitComposition(client) } }
                precondition(explicitCycle(client, controller))
                controller.drainReconversionTimers()
                precondition(client.documentText == "gksrmf", "idle callback cannot cancel receipt: \(phase), delayed=\(delayed)")
                precondition(client.insertTextCallCount == inserts + 1 && client.setMarkedTextCallCount == marks)
            }
        }
    }

    private static func testDelimiterRefusedOldEcho() {
        let (client, controller) = localFixture()
        let text = client.documentText, inserts = client.insertTextCallCount
        client.setPartialDocumentReads(true)
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
        client.setPartialDocumentReads(false)
        // Simulate an old host echo after the forwarded deletion. It must not revive
        // the adjacent window when the delimiter preflight was unavailable.
        precondition(explicitCycle(client, controller))
        controller.drainReconversionTimers()
        precondition(client.documentText == text && client.insertTextCallCount == inserts)
        precondition(localLearning() == nil)
        precondition(press("g", keyCode: 0, controller: controller, client: client), "cancelled ticket cannot leave core busy")
    }

    private static func testDelimiterForeignSurrogate() {
        let (client, controller) = localFixture(prefix: "Q ", suffix: "🚀")
        let original = client.documentText, caret = client.nativeSelection
        let reads = client.stringFromRangeReadCount, inserts = client.insertTextCallCount
        var foreign = false
        func observe() {
            let count = client.stringFromRangeReadCount - reads
            if count == 3 && !foreign {
                foreign = true
                client.setSelection(NSRange(location: 1, length: 1)); client.typeText("!")
                client.setSelection(caret)
            } else if count == 5 {
                client.setSelection(NSRange(location: 1, length: 1)); client.typeText(" ")
                client.setSelection(caret)
            }
            client.setReadCallback { observe() }
        }
        client.setReadCallback { observe() }
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
        client.setReadCallback {}
        precondition(foreign, "fixture must expose foreign prefix in the half-surrogate read")
        client.setSelection(NSRange(location: 0, length: client.documentText.utf16.count)); client.typeText(original)
        client.setSelection(caret)
        hostBackspace(client)
        precondition(explicitCycle(client, controller))
        controller.drainReconversionTimers()
        precondition(client.documentText == "Q 한글🚀" && client.insertTextCallCount == inserts,
                     "later old prefix cannot erase a foreign positive observation")
        precondition(localLearning() == nil)
    }

    private static func testSegmentNestedReceipt() {
        do {
            let (client, controller) = localFixture()
            precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
            hostBackspace(client)
            controller.drainReconversionTimers()
            client.setInsertTextCallback {
                precondition(!press("x", keyCode: 0, controller: controller, client: client),
                             "nested segment input must go to the host")
                client.typeText("x")
            }
            precondition(explicitCycle(client, controller))
            client.setInsertTextCallback(nil)
            precondition(client.documentText == "gksrmfx")
            let marks = client.setMarkedTextCallCount
            precondition(press("d", keyCode: 0, controller: controller, client: client))
            precondition(client.setMarkedTextCallCount == marks + 1)
        }
        let (client, controller) = localFixture()
        precondition(!press("\u{7f}", keyCode: 51, controller: controller, client: client))
        hostBackspace(client)
        controller.drainReconversionTimers()
        let inserts = client.insertTextCallCount
        var nested = false
        client.setReadCallback {
            nested = true
            client.setInsertTextCallback { client.setPartialDocumentReads(true) }
            precondition(explicitCycle(client, controller))
        }
        precondition(explicitCycle(client, controller))
        precondition(nested && client.documentText == "gksrmf" && client.insertTextCallCount == inserts + 1)
        client.setPartialDocumentReads(false)
        controller.drainReconversionTimers()
        precondition(explicitCycle(client, controller))
        controller.drainReconversionTimers()
        precondition(client.documentText == "한글" && client.insertTextCallCount == inserts + 2,
                     "superseded outer cycle must preserve the newer acknowledged segment")
    }

    private static func makeController(_ client: RecordingClient) -> TestTacitController {
        guard let controller = TestTacitController(server: nil, delegate: nil, client: client) else {
            preconditionFailure("Failed to initialize isolated IMKInputController")
        }
        return controller
    }

    private static func press(_ characters: String, keyCode: UInt16, controller: TestTacitController, client: RecordingClient, modifiers: NSEvent.ModifierFlags = [], timestamp suppliedTimestamp: TimeInterval? = nil, repeating: Bool = false) -> Bool {
        let timestamp = suppliedTimestamp ?? gestureTime
        if suppliedTimestamp == nil { gestureTime += 0.001 }
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: timestamp,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: repeating,
            keyCode: keyCode
        ) else {
            preconditionFailure("Failed to construct synthetic key event for \(String(reflecting: characters))")
        }
        precondition(event.timestamp == timestamp || (event.timestamp.isNaN && timestamp.isNaN))
        precondition(event.modifierFlags == modifiers && event.isARepeat == repeating, "fixture must preserve native key metadata")
        return controller.handle(event, client: client)
    }

    private static var gestureTime: TimeInterval = 10

    private static func heldShift(_ controller: TestTacitController, _ client: RecordingClient,
                                  time suppliedTime: TimeInterval? = nil) {
        let time = suppliedTime ?? gestureTime
        gestureTime = max(gestureTime, time + 1)
        // Deliberately no manufactured all-up: callers must establish real baseline
        // evidence through earlier events, just as the production controller requires.
        precondition(!flags(56, sides: 0, time: time, controller, client, aggregate: true))
        precondition(!flags(60, sides: 0, time: time + 0.300, controller, client, aggregate: true))
        precondition(!flags(60, sides: 0, time: time + 0.350, controller, client, aggregate: true))
        precondition(!flags(56, sides: 0, time: time + 0.400, controller, client))
    }

    private static func flags(_ keyCode: UInt16, sides: UInt, time: TimeInterval,
                              _ controller: TestTacitController, _ client: RecordingClient,
                              extra: NSEvent.ModifierFlags = [], aggregate: Bool? = nil) -> Bool {
        var modifiers = NSEvent.ModifierFlags(rawValue: sides)
        if aggregate ?? (sides != 0) { modifiers.insert(.shift) }
        modifiers.formUnion(extra)
        // Actual IMK strips device-dependent lowbits. Every fixture enters the
        // production controller with only the aggregate device-independent flags.
        modifiers.formIntersection(.deviceIndependentFlagsMask)
        guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero,
                                          modifierFlags: modifiers, timestamp: time,
                                          windowNumber: 0, context: nil, characters: "",
                                          charactersIgnoringModifiers: "", isARepeat: false,
                                          keyCode: keyCode) else {
            preconditionFailure("Cannot construct native flagsChanged event")
        }
        precondition(event.type == .flagsChanged && event.keyCode == keyCode)
        precondition(event.timestamp == time || (event.timestamp.isNaN && time.isNaN))
        precondition(event.modifierFlags == modifiers, "fixture must preserve the exact supplied native flags")
        return controller.handle(event, client: client)
    }

    private static func expectNoGestureReads(_ client: RecordingClient, _ message: String) {
        precondition(client.selectionReadCount + client.markedRangeReadCount + client.substringReadCount + client.lengthReadCount == 0, message)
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
