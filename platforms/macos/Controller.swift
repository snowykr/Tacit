import Cocoa
import InputMethodKit
import Carbon.HIToolbox

/// Key kinds, as in tacit.h.
private enum Kind: Int32 {
    case letter = 0, printable, delete, escape, cycle, enter, tab, other
}

private let noRange = NSRange(location: NSNotFound, length: NSNotFound)

private struct RecentReply: Decodable {
    let status: String
    let id: String?
    let occurrence: String?
    let range: RecentRange?
    let text: String?
    let boundary: String?
    let stage: String?
    let action: String?
    let caret: Int?
    let reason: String?
}

private func isNavigationKey(_ code: UInt16) -> Bool {
    switch code {
    case 123, 124, 125, 126, 115, 119, 116, 121: return true
    default: return false
    }
}

/// Grammar for a faithful IMK flagsChanged stream. IMK strips sided lowbits:
/// an observed all-up baseline, ordered codes and phases distinguish presses and
/// releases, not physically authenticate indistinguishable forged/lost events.
private struct HeldShiftGesture {
    private enum Phase { case blocked, idle, left, right }
    private var phase = Phase.blocked
    private var began: TimeInterval = 0
    private var latest: TimeInterval?

    // Interruption invalidates baseline evidence, but never resets the replay watermark.
    mutating func cancel() {
        phase = .blocked
        began = 0
    }

    // Same-owner settlement is not a modifier transition. Retain an already
    // observed all-up baseline, but interrupt every active or uncertain chord.
    // No timestamp, ownership boundary, or applying callback can rearm here.
    mutating func settle() {
        if phase != .idle { cancel() }
    }

    private mutating func advanceClock(_ time: TimeInterval) -> Bool {
        guard time.isFinite, time >= 0, latest.map({ time > $0 }) ?? true else { return false }
        latest = time
        return true
    }

    mutating func keyDown(_ event: NSEvent) {
        guard advanceClock(event.timestamp) else { cancel(); return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isEmpty {
            cancel()
            phase = .idle
        } else if phase == .idle, isNavigationKey(event.keyCode),
                  flags.subtracting([.function, .numericPad]).isEmpty {
            // Navigation flags may be event metadata, not a held Fn key.
            // Preserve known idle only: ambiguous metadata cannot create it or
            // revive an active/interrupted chord, including an observed Fn press.
            return
        } else {
            cancel()
        }
    }

    mutating func suppress(_ event: NSEvent) {
        _ = advanceClock(event.timestamp)
        cancel() // Even all-up while applying cannot establish a reusable baseline.
    }

    mutating func update(_ event: NSEvent) -> Bool {
        let time = event.timestamp
        guard advanceClock(time) else { cancel(); return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.subtracting(.shift).isEmpty else { cancel(); return false }
        // Chronological all-up rearms, including a non-Shift modifier release.
        // Releasing left never dispatches or confirms an owned mark.
        guard flags.contains(.shift) else {
            cancel()
            phase = .idle
            return false
        }
        let code = event.keyCode
        guard code == 56 || code == 60 else { cancel(); return false }
        switch phase {
        case .blocked: break
        case .idle:
            guard code == 56 else { cancel(); return false }
            began = time
            phase = .left
        case .left:
            guard code == 60 else { cancel(); return false }
            // Track early presses too: only a later fresh right press can fire.
            // Absolute deadlines avoid subtraction rounding at exactly 300ms.
            phase = .right
            return time >= began + 0.300
        case .right:
            guard code == 60 else { cancel(); return false } // Left up, right held.
            phase = .left // Right up: no timer, repeat, or total left-hold limit.
        }
        return false
    }
}

@objc(TacitController)
class TacitController: IMKInputController {
    // IMK creates a controller per client session, never a shared native transaction.
    private let ime: OpaquePointer? = ts_new(nil)
    private var composition = InputComposition()
    private var owner: ObjectIdentifier?
    private var generation: UInt64 = 0
    private var applying = false
    private var deferredCommit = false
    private var historicalOpen = false
    private var historicalOwnership: HistoricalOwnership?
    private var historyRevision: UInt64 = 0
    private var dispatchRevision: UInt64 = 0
    private var boundaryPending = false
    private var pendingWordProof: PendingWordProof?
    private var delayedCapture: PendingWordProof?
    private var delayedCaptureMovedLeft = false
    private var queuedExplicitCycle = false
    private var localEdit: PendingLocalEdit?
    private var pendingDelete: PendingDelete?
    private var deleteReading = false
    private var heldShift = HeldShiftGesture()

    deinit {
        if let ime = ime { ts_free(ime) }
    }

    private struct Session {
        let owner: ObjectIdentifier
        let generation: UInt64
    }

    private struct PendingWordProof {
        let session: Session
        let id: String
        let range: NSRange
        let word: String
        let delimiter: String
        let dispatchRevision: UInt64
        let historyRevision: UInt64
    }

    private struct PendingLocalEdit {
        let session: Session
        let id: String
        let range: NSRange
        let expected: String
        let before: LocalObservation
        let caret: Int
        let dispatchRevision: UInt64
        let historyRevision: UInt64
    }

    private struct PendingDelete {
        let session: Session
        let id: String
        let dispatchRevision: UInt64
        let historyRevision: UInt64
    }

    private struct PendingHistoricalEdit {
        let session: Session
        let id: String
        let range: NSRange
        let text: String
        let before: RecentSnapshot
    }

    private struct HistoricalOwnership {
        let session: Session
        let id: String
        let range: NSRange
        let text: String
        let snapshot: RecentSnapshot
    }

    private func session(_ input: IMKTextInput) -> Session? {
        let identity = ObjectIdentifier(input as AnyObject)
        guard owner == identity else { return nil }
        return Session(owner: identity, generation: generation)
    }

    private func callbackSession(_ sender: Any?) -> (IMKTextInput, Session)? {
        guard let identity = owner else { return nil }
        let token = Session(owner: identity, generation: generation)
        let input: IMKTextInput
        if let provided = sender as? IMKTextInput {
            guard ObjectIdentifier(provided as AnyObject) == identity else { return nil }
            input = provided
        } else {
            guard current(token), let client = self.client() else { return nil }
            input = client
        }
        guard ObjectIdentifier(input as AnyObject) == identity, current(token) else { return nil }
        return (input, token)
    }

    /// A stale callback must never tear down the session activated inside that callback.
    private func current(_ token: Session) -> Bool {
        guard owner == token.owner, generation == token.generation else { return false }
        guard !secureInputEnabled() else { discard(); return false }
        return true
    }

    private func discard(_ token: Session) {
        guard owner == token.owner, generation == token.generation else { return }
        discard()
    }

    override func activateServer(_ sender: Any!) {
        discard()
        owner = nil
        guard let ime = ime, let input = sender as? IMKTextInput else { return }
        let activationGeneration = generation
        func currentActivation() -> Bool {
            guard generation == activationGeneration, owner == nil else { return false }
            guard !secureInputEnabled() else { discard(); return false }
            return true
        }
        guard currentActivation() else { return }
        // Keep reentrant keys unowned until metadata and core policy are coherent.
        // The rule key is the last component of the application's bundle id.
        let bundle = input.bundleIdentifier()
        guard currentActivation() else { return }
        let app = bundle.map { String($0.split(separator: ".").last ?? "").lowercased() }
        let access = input.supportsProperty(UInt32(kTSMDocumentSupportDocumentAccessPropertyTag))
        guard currentActivation() else { return }
        ts_activate(ime, app)
        guard currentActivation() else { return }
        owner = ObjectIdentifier(input as AnyObject)
        _ = recent(["type": "enable", "enabled": access])
    }

    override func deactivateServer(_ sender: Any!) {
        guard let (input, token) = callbackSession(sender) else { return }
        commitComposition(input)
        guard owner == token.owner, generation == token.generation else { return }
        discard()
        owner = nil
        if let ime = ime { ts_reset(ime) }
    }

    override func commitComposition(_ sender: Any!) {
        guard let ime = ime, let (input, token) = callbackSession(sender) else { return }
        if applying {
            heldShift.cancel()
            deferredCommit = true
            return
        }
        if pendingDelete != nil { settleDelete(input, token) }
        guard current(token) else { return }
        if localEdit != nil { invalidateHistory() }
        if historicalOpen {
            heldShift.cancel()
            _ = historical("confirm", input)
            return
        }
        heldShift.settle()
        // End the bridge-owned composition before native callbacks. Its ordinary I reply
        // owns the one insertion; reentrant commit is coalesced, never a second insert.
        guard current(token) else { return }
        if composition.markedText != nil { dispatchRevision &+= 1 }
        _ = run(ts_end_composition(ime), input, token)
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue | NSEvent.EventTypeMask.flagsChanged.rawValue)
    }

    func secureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let ime = ime, let event = event,
              event.type == .keyDown || event.type == .flagsChanged,
              let input = sender as? IMKTextInput else { return false }
        // Capture ownership before any client read, and recheck it after every callback.
        guard let token = session(input) else { heldShift.suppress(event); return false }
        guard current(token) else { heldShift.suppress(event); return false }
        if !applying, pendingDelete != nil { settleDelete(input, token) }
        guard current(token) else { heldShift.suppress(event); return false }
        if applying && deleteReading { dispatchRevision &+= 1 }
        if event.type == .flagsChanged {
            if applying { heldShift.suppress(event); return false }
            if heldShift.update(event), current(token) { _ = dispatchCycle(input, token) }
            return false // The host always receives its original modifier event.
        }
        if applying { heldShift.suppress(event) }
        else { heldShift.keyDown(event) }

        let explicitCycle = event.keyCode == 49 &&
            event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .shift
        if explicitCycle {
            heldShift.cancel()
            // One intent while capture settles; issued replacements reject/coalesce repeats.
            if localEdit != nil || applying { return true }
            queuedExplicitCycle = true
            let consumed = delayedCapture != nil ? true : dispatchCycle(input, token, allowLocal: true)
            if delayedCapture == nil { queuedExplicitCycle = false }
            return consumed
        }
        if delayedCapture != nil, !delayedCaptureMovedLeft, !applying,
           event.keyCode == 123, !event.isARepeat,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad]).isEmpty {
            // Exactly one host Left after Space is navigation evidence, not an edit.
            // Do not reconcile the stale bridge context or retire its unaccepted ticket.
            delayedCaptureMovedLeft = true
            return false
        }
        if localEdit != nil || delayedCapture != nil {
            // A timer never owns ordinary input. Cancel its authority before processing
            // this event. During a synchronous native callback, forward it to the host.
            let nativeCallback = applying
            invalidateHistory()
            if nativeCallback { return false }
        }

        // Shift+Esc is an ordinary host shortcut, never historical cancel/cycle.
        if event.keyCode == 53, event.modifierFlags.contains(.shift) {
            commitComposition(input)
            // A nested shortcut coalesces settlement after the in-flight receipt;
            // invalidating its pending proposal here would destroy that ownership.
            guard current(token), !applying else { return false }
            invalidateHistory()
            return false
        }
        if applying { return true }
        if boundaryPending, !acknowledgeCapture(input, boundary: true, token: token) { return current(token) }
        guard current(token) else { return false }
        var scalar: UInt32 = 0
        var kind = Kind.other
        let mods = event.modifierFlags.intersection([.command, .control, .option, .function])
        if mods.isEmpty {
            switch event.keyCode {
            case 51: kind = .delete
            case 53: kind = .escape
            case 36, 76: kind = .enter
            case 48: kind = .tab
            default:
                if let c = event.characters?.unicodeScalars.first, c.value >= 0x20, c.value <= 0x7e {
                    scalar = c.value
                    kind = (c.value | 0x20) >= 0x61 && (c.value | 0x20) <= 0x7a ? .letter : .printable
                }
            }
        }
        if historicalOpen {
            switch kind {
            case .escape: _ = historical("cancel", input); return true
            case .enter: _ = historical("confirm", input); return true
            default:
                // An uncertain termination consumes the original event without dispatching it.
                guard historical("confirm", input) == .applied else { return true }
            }
        } else if composition.markedText == nil && kind == .escape {
            // Core alone owns escape_to_app policy.
            switch historical("open", input) {
            case .applied, .failed: return true
            case .none: break
            }
        }
        guard current(token) else { return false }
        guard let before = textBeforeCaret(input, token), current(token) else { return current(token) }
        if event.modifierFlags.contains(.option), event.keyCode == 49 {
            invalidateHistory()
            guard current(token) else { return false }
            dispatchRevision &+= 1
            return run(ts_toggle_pause(ime, before.text, before.bridgeStart), input, token)
        }
        // Navigation alone retains anchors. Observed editing/shortcuts conservatively drop
        // history rather than trying to rebase external mutations or infer their identity.
        let navigation = isNavigationKey(event.keyCode)
        let shortcuts = navigation ? mods.subtracting(.function) : mods
        let candidateDelete = kind == .delete && composition.markedText == nil &&
            event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
        if !candidateDelete && (kind == .delete || (kind == .other && !navigation) || !shortcuts.isEmpty) {
            invalidateHistory()
        }
        guard current(token) else { return false }
        dispatchRevision &+= 1
        let consumed = run(ts_key(ime, kind.rawValue, scalar, before.text, before.bridgeStart), input, token)
        guard candidateDelete, current(token) else { return consumed }
        if consumed { invalidateHistory(); return consumed }
        prepareDelete(input, token)
        return false
    }

    /// The same Cycle command owns current composition and historical transactions.
    /// A fresh right press after the left-hold threshold reaches this dispatcher.
    private func dispatchCycle(_ input: IMKTextInput, _ token: Session, allowLocal: Bool = false) -> Bool {
        guard let ime = ime, current(token) else { return false }
        if delayedCapture != nil || localEdit != nil { return true }
        if boundaryPending, !acknowledgeCapture(input, boundary: true, token: token) {
            if current(token) { heldShift.cancel() }
            return current(token)
        }
        guard current(token) else { return false }
        if delayedCapture != nil { return true }
        if historicalOpen {
            if historical("cycle", input) == .failed, current(token) { heldShift.cancel() }
            return true
        }
        if composition.markedText == nil {
            switch historical("cycle", input, allowLocal: allowLocal) {
            case .applied: return true
            case .failed:
                if current(token) { heldShift.cancel() }
                return true
            case .none: break
            }
        }
        // Preserve the existing independently validated adjacent-window cycle. A local
        // refusal never reaches this fallback; only absence of a local target does.
        guard current(token) else { return false }
        guard let before = textBeforeCaret(input, token), current(token) else {
            if current(token) { heldShift.cancel() }
            return current(token)
        }
        dispatchRevision &+= 1
        return run(ts_key(ime, Kind.cycle.rawValue, 0, before.text, before.bridgeStart), input, token)
    }

    private func hasAccess(_ input: IMKTextInput, _ token: Session) -> Bool? {
        guard current(token) else { return nil }
        let access = input.supportsProperty(UInt32(kTSMDocumentSupportDocumentAccessPropertyTag))
        return current(token) ? access : nil
    }

    /// Optional ordinary context. Never query unreliable echoes while owning an ordinary mark.
    private func textBeforeCaret(_ input: IMKTextInput, _ token: Session) -> InputContext? {
        let revision = dispatchRevision
        func uninterrupted() -> Bool { current(token) && dispatchRevision == revision }
        guard uninterrupted() else { return nil }
        if composition.markedText != nil { return InputContext(text: nil, start: composition.start) }
        let observedAccess = hasAccess(input, token)
        guard uninterrupted(), let access = observedAccess else { return nil }
        guard access else {
            invalidateHistory()
            return InputContext(text: nil, start: nil)
        }
        let selected = input.selectedRange()
        guard uninterrupted() else { return nil }
        let marked = input.markedRange()
        guard uninterrupted() else { return nil }
        guard let _ = RecentRange(selected) else {
            invalidateHistory()
            return InputContext(text: nil, start: nil)
        }
        let context = InputTextContext(selected: selected, marked: marked)
        let before = context.context { input.attributedSubstring(from: $0)?.string }
        guard uninterrupted() else { return nil }
        // Local invalidation follows the last getter, so it cannot mimic supersession.
        if selected.length != 0 || before.text == nil { invalidateHistory() }
        return before
    }

    private func recent(_ request: [String: Any]) -> RecentReply? {
        guard let ime = ime, let data = try? JSONSerialization.data(withJSONObject: request),
              data.count <= 64 * 1024, let json = String(data: data, encoding: .utf8),
              let reply = ts_reconversion(ime, json) else { return nil }
        defer { ts_string_free(reply) }
        let count = strlen(reply)
        guard count <= 64 * 1024 else { return nil }
        return try? JSONDecoder().decode(RecentReply.self, from: Data(bytes: reply, count: count))
    }

    private func sameSnapshot(_ a: RecentSnapshot?, _ b: RecentSnapshot?) -> Bool {
        guard let a = a, let b = b else { return false }
        return a.documentLength == b.documentLength && a.start == b.start &&
            a.selected == b.selected && a.marked == b.marked && a.text.utf16.elementsEqual(b.text.utf16)
    }

    private func prepareDelete(_ input: IMKTextInput, _ token: Session) {
        let revision = dispatchRevision
        let history = historyRevision
        applying = true
        deleteReading = true
        deferredCommit = false
        let first = snapshot(input, token)
        let second = snapshot(input, token)
        guard current(token) else { return }
        deleteReading = false
        let commit = deferredCommit
        let uninterrupted = dispatchRevision == revision && historyRevision == history && !commit
        applying = false
        deferredCommit = false
        guard uninterrupted, let first = first, sameSnapshot(first, second) else {
            invalidateHistory()
            if commit { commitComposition(input) }
            return
        }
        let reply = recent(["type": "delete_prepare", "snapshot": first.json])
        guard current(token), dispatchRevision == revision, historyRevision == history,
              reply?.status == "delete_ready", let id = reply?.id else {
            if current(token) { invalidateHistory() }
            return
        }
        pendingDelete = PendingDelete(session: token, id: id, dispatchRevision: revision, historyRevision: history)
    }

    private func settleDelete(_ input: IMKTextInput, _ token: Session) {
        guard let pending = pendingDelete else { return }
        pendingDelete = nil
        guard pending.session.owner == token.owner, pending.session.generation == token.generation,
              pending.dispatchRevision == dispatchRevision, pending.historyRevision == historyRevision else {
            invalidateHistory(); return
        }
        applying = true
        deleteReading = true
        deferredCommit = false
        let first = snapshot(input, token)
        let second = snapshot(input, token)
        guard current(token) else { return }
        deleteReading = false
        let commit = deferredCommit
        let uninterrupted = pending.dispatchRevision == dispatchRevision && pending.historyRevision == historyRevision && !commit
        applying = false
        deferredCommit = false
        let observed: RecentSnapshot? = uninterrupted && sameSnapshot(first, second) ? first : nil
        let reply = recent(["type": "delete_ack", "id": pending.id,
                            "snapshot": observed.map { $0.json as Any } ?? NSNull()])
        guard current(token) else { return }
        if reply?.status != "accepted" { invalidateHistory() }
        if commit { commitComposition(input) }
    }

    private func invalidateHistory() {
        dispatchRevision &+= 1
        historyRevision &+= 1
        historicalOwnership = nil
        historicalOpen = false
        boundaryPending = false
        pendingWordProof = nil
        delayedCapture = nil
        delayedCaptureMovedLeft = false
        queuedExplicitCycle = false
        localEdit = nil
        pendingDelete = nil
        _ = recent(["type": "invalidate"])
    }

    /// Security/anomaly teardown is deliberately not ordinary reset/finalization/learning.
    private func discard() {
        heldShift.cancel()
        generation &+= 1
        composition.reset()
        historicalOwnership = nil
        historicalOpen = false
        boundaryPending = false
        pendingWordProof = nil
        delayedCapture = nil
        delayedCaptureMovedLeft = false
        queuedExplicitCycle = false
        localEdit = nil
        pendingDelete = nil
        deleteReading = false
        deferredCommit = false
        applying = false
        if let ime = ime { ts_discard(ime) }
    }

    private func snapshot(_ input: IMKTextInput, _ token: Session,
                          ignoringMark: Bool = false,
                          onUnavailableExtent: (() -> Void)? = nil) -> RecentSnapshot? {
        let revision = dispatchRevision
        func uninterrupted() -> Bool { current(token) && dispatchRevision == revision }
        let access = hasAccess(input, token)
        guard uninterrupted(), access == true else { return nil }
        let length = input.length()
        guard uninterrupted() else { return nil }
        let selected = input.selectedRange()
        guard uninterrupted() else { return nil }
        // Only an issued historical mark may bypass the unreliable proxy echo.
        // Final insertion and pre-opening snapshots always observe the raw mark.
        let marked = ignoringMark ? noRange : input.markedRange()
        guard uninterrupted() else { return nil }
        // Classify this existing observation, not a second probe or an invented
        // document end. Ordinary adjacent conversion has its own exact receipt.
        if length == 0, let selection = RecentRange(selected), selection.length == 0,
           selection.location > 0, RecentRange.isAbsentMark(marked) {
            onUnavailableExtent?()
        }
        let result = RecentSnapshot.read(documentLength: length, selected: selected, marked: marked) {
            input.string(from: $0, actualRange: &$1)
        }
        return uninterrupted() ? result : nil
    }

    private func historicalSnapshot(_ input: IMKTextInput, _ token: Session) -> RecentSnapshot? {
        guard historicalOpen else {
            guard historicalOwnership == nil else { return nil }
            return snapshot(input, token)
        }
        guard let owned = historicalOwnership,
              owned.session.owner == token.owner, owned.session.generation == token.generation,
              owned.snapshot.marked == RecentRange(owned.range),
              owned.range.length == owned.text.utf16.count,
              let observed = snapshot(input, token, ignoringMark: true), current(token),
              owned.snapshot.validatesReplacement(of: owned.range, with: owned.text, after: observed) else { return nil }
        // Same absolute word, caret, length and common outside context as the accepted
        // receipt. Document-window shifts retain their actual origins; no rebasing.
        return observed.withOwnedMark(owned.range)
    }

    /// No length query on capture: the core supplies the exact word/boundary range.
    /// False stops a superseded caller without discarding its newer same-owner operation.
    private func acknowledgeCapture(_ input: IMKTextInput, boundary: Bool, token: Session) -> Bool {
        let revision = dispatchRevision
        let history = historyRevision
        func uninterrupted() -> Bool {
            current(token) && dispatchRevision == revision && historyRevision == history
        }
        guard uninterrupted() else { return false }
        guard let capture = recent(["type": "capture"]) else { discard(token); return false }
        guard capture.status == "capture" else {
            boundaryPending = false
            pendingWordProof = nil
            return true
        }
        guard let id = capture.id, let stage = capture.stage, let word = capture.text,
              let delimiter = capture.boundary, let range = capture.range?.native,
              (stage == "boundary") == boundary else {
            boundaryPending = false
            pendingWordProof = nil
            return true
        }
        // Claim before any client callback so a nested event cannot consume this receipt.
        let proof = pendingWordProof
        boundaryPending = false
        pendingWordProof = nil
        let extra = boundary ? delimiter.utf16.count : 0
        guard extra <= 2, range.length <= 1024, range.location < NSNotFound - range.length - extra else {
            discard(token); return false
        }
        let access = hasAccess(input, token)
        guard uninterrupted() else { return false }
        guard access == true else { discard(token); return false }
        let requested = NSRange(location: range.location, length: range.length + extra)
        let selected = input.selectedRange()
        guard uninterrupted() else { return false }
        let marked = input.markedRange()
        guard uninterrupted() else { return false }
        var actual = noRange
        let text = input.string(from: requested, actualRange: &actual)
        guard uninterrupted() else { return false }
        let expected = word + (boundary ? delimiter : "")
        func exact(_ a: String, _ b: String) -> Bool { Array(a.utf16) == Array(b.utf16) }
        let proven = boundary && proof.map {
            $0.session.owner == token.owner && $0.session.generation == token.generation &&
            $0.id == id && $0.range == range && exact($0.word, word) &&
            exact($0.delimiter, delimiter) && $0.dispatchRevision == revision &&
            $0.historyRevision == history
        } == true
        var stable = true
        if proven {
            let selectedAgain = input.selectedRange()
            guard uninterrupted() else { return false }
            let markedAgain = input.markedRange()
            guard uninterrupted() else { return false }
            var actualAgain = noRange
            let textAgain = input.string(from: requested, actualRange: &actualAgain)
            guard uninterrupted() else { return false }
            stable = selectedAgain == selected && markedAgain == marked && actualAgain == actual &&
                textAgain.map { value in text.map { exact(value, $0) } ?? false } == true
        }
        let units = Array(expected.utf16)
        let offset = selected.location >= requested.location ? selected.location - requested.location : -1
        let scalarBoundary = offset >= 0 && offset <= units.count &&
            (offset == 0 || offset == units.count || !(0xD800...0xDBFF).contains(units[offset - 1]) ||
             !(0xDC00...0xDFFF).contains(units[offset]))
        let validSelection = selected.length == 0 &&
            (selected.location == NSMaxRange(requested) || (proven && scalarBoundary))
        let observation: [String: Any]?
        if let text = text, actual == requested, exact(text, expected), stable, validSelection,
           RecentRange.isAbsentMark(marked),
           let selection = RecentRange(selected),
           let observed = RecentRange(actual) {
            observation = ["range": observed.json, "text": text, "selected": selection.json, "marked": NSNull()]
        } else {
            observation = nil
        }
        guard uninterrupted() else { return false }
        if observation == nil, !delimiter.isEmpty, RecentRange.isAbsentMark(marked),
           let selection = RecentRange(selected), selection.length == 0,
           (stage == "word" || !stable || actual != requested || (text.map({ !exact($0, expected) }) ?? true)) {
            // Native IPC may still expose the old mark/word echo just after insertText.
            // Retain the immutable issued ticket, not an accepted Word-stage receipt.
            let pending = PendingWordProof(session: token, id: id, range: range, word: word,
                                           delimiter: delimiter, dispatchRevision: revision,
                                           historyRevision: history)
            delayedCapture = pending
            delayedCaptureMovedLeft = false
            scheduleReconversionRead(after: 0.050) { [weak self] in
                self?.settleCommittedCapture(input, pending, final: false)
            }
            return true
        }
        let reply = recent(["type": "capture_ack", "id": id, "stage": stage,
                            "observation": observation.map { $0 as Any } ?? NSNull()])
        guard reply?.status == "accepted" else {
            // A failed pending receipt removes only its unacknowledged occurrence when
            // the observed document is otherwise intact. Changed text/access is anomalous.
            if boundary, reply?.status == "rejected", stable,
               text.map({ exact($0, word + delimiter) }) == true,
               actual == requested, RecentRange.isAbsentMark(marked),
               let _ = RecentRange(selected), selected.length == 0 { return true }
            discard(token)
            return false
        }
        boundaryPending = stage == "word" && !delimiter.isEmpty
        if boundaryPending {
            pendingWordProof = PendingWordProof(session: token, id: id, range: range, word: word,
                                               delimiter: delimiter, dispatchRevision: revision,
                                               historyRevision: history)
        }
        return true
    }

    /// A short bounded IPC settlement window, injectable without real timers in tests.
    func scheduleReconversionRead(after delay: TimeInterval, _ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
    }

    private func localObservation(_ input: IMKTextInput, _ token: Session,
                                  range: NSRange, allowedCarets: Set<Int>? = nil,
                                  onInvalid: (() -> Void)? = nil) -> LocalObservation? {
        let dispatch = dispatchRevision, history = historyRevision
        func uninterrupted() -> Bool {
            current(token) && dispatchRevision == dispatch && historyRevision == history
        }
        guard uninterrupted() else { return nil }
        let access = hasAccess(input, token)
        guard uninterrupted() else { return nil }
        guard access == true else { onInvalid?(); return nil }
        let selected = input.selectedRange()
        guard uninterrupted() else { return nil }
        let marked = input.markedRange()
        guard uninterrupted() else { return nil }
        guard let selection = RecentRange(selected), selection.length == 0,
              allowedCarets.map({ $0.contains(selected.location) }) ?? true,
              RecentRange.isAbsentMark(marked) else { onInvalid?(); return nil }
        let observation = LocalObservation.read(range: range, selected: selected, marked: marked) {
            input.string(from: $0, actualRange: &$1)
        }
        return uninterrupted() ? observation : nil
    }

    private func settleCommittedCapture(_ input: IMKTextInput, _ pending: PendingWordProof, final: Bool) {
        let token = pending.session
        func uninterrupted() -> Bool {
            current(token) && delayedCapture?.id == pending.id &&
                dispatchRevision == pending.dispatchRevision && historyRevision == pending.historyRevision
        }
        guard uninterrupted(), !pending.delimiter.isEmpty else { return }
        let range = NSRange(location: pending.range.location,
                            length: pending.range.length + pending.delimiter.utf16.count)
        let movedLeft = delayedCaptureMovedLeft
        let caret = NSMaxRange(range) - (movedLeft ? 1 : 0)
        var invalid = movedLeft && pending.delimiter != " "
        let first = localObservation(input, token, range: range, allowedCarets: [caret], onInvalid: { invalid = true })
        guard uninterrupted() else { return }
        let second = localObservation(input, token, range: range, allowedCarets: [caret], onInvalid: { invalid = true })
        guard uninterrupted() else { return }
        if invalid || movedLeft != delayedCaptureMovedLeft || [first, second].compactMap({ $0 }).contains(where: {
            !$0.text.utf16.elementsEqual((pending.word + pending.delimiter).utf16) ||
                $0.selected.native != NSRange(location: caret, length: 0)
        }) { invalidateHistory(); return }
        if let first = first, let second = second, first.matches(second),
           first.text.utf16.elementsEqual((pending.word + pending.delimiter).utf16),
           first.selected.native == NSRange(location: caret, length: 0) {
            let ack = recent(["type": "capture_committed", "id": pending.id,
                              "moved_left": movedLeft, "observation": first.json])
            guard uninterrupted() else { return }
            guard ack?.status == "accepted" else { invalidateHistory(); return }
            let execute = queuedExplicitCycle
            delayedCapture = nil
            delayedCaptureMovedLeft = false
            queuedExplicitCycle = false
            if execute { _ = dispatchCycle(input, token, allowLocal: true) }
        } else if !final {
            scheduleReconversionRead(after: 0.150) { [weak self] in
                self?.settleCommittedCapture(input, pending, final: true)
            }
        } else {
            invalidateHistory()
        }
    }

    /// A committed local transaction never manufactures a document extent or native mark.
    private func localCycle(_ input: IMKTextInput, _ token: Session) -> HistoricalResult {
        guard current(token), !applying, localEdit == nil, delayedCapture == nil,
              composition.markedText == nil, !historicalOpen else { return .failed }
        let dispatch = dispatchRevision, history = historyRevision
        func uninterrupted() -> Bool {
            current(token) && dispatchRevision == dispatch && historyRevision == history
        }
        let selected = input.selectedRange()
        guard uninterrupted(), let selection = RecentRange(selected) else { return .failed }
        let target = recent(["type": "local_read", "selected": selection.json])
        guard uninterrupted() else { return .failed }
        if target?.status == "none" || target?.status == "disabled" { return .none }
        guard target?.status == "local_target", let window = target?.range?.native else {
            invalidateHistory(); return .failed
        }
        let first = localObservation(input, token, range: window)
        guard uninterrupted() else { return .failed }
        let second = localObservation(input, token, range: window)
        guard uninterrupted() else { return .failed }
        guard let before = first, let second = second, before.matches(second), before.selected == selection else {
            invalidateHistory(); return .failed
        }
        let proposal = recent(["type": "local_prepare", "observation": before.json])
        guard uninterrupted() else { return .failed }
        guard proposal?.status == "edit", proposal?.action == "insert", let id = proposal?.id,
              let range = proposal?.range?.native, let text = proposal?.text, let caret = proposal?.caret,
              range.length > 0, range.location >= window.location,
              NSMaxRange(range) <= NSMaxRange(window), !text.isEmpty, text.utf16.count <= 1024,
              text.utf16.count < NSNotFound - range.location,
              caret == range.location + text.utf16.count else {
            invalidateHistory(); return .failed
        }
        let expected = (before.text as NSString).replacingCharacters(
            in: NSRange(location: range.location - window.location, length: range.length), with: text)
        let resultWindow = NSRange(location: window.location, length: expected.utf16.count)
        guard let _ = RecentRange(resultWindow), resultWindow.length <= 4098 else {
            invalidateHistory(); return .failed
        }
        dispatchRevision &+= 1
        let pending = PendingLocalEdit(session: token, id: id, range: resultWindow, expected: expected,
                                       before: before, caret: caret, dispatchRevision: dispatchRevision, historyRevision: history)
        localEdit = pending
        applying = true
        deferredCommit = false
        input.insertText(text, replacementRange: range)
        guard current(token) else { return .failed }
        applying = false
        guard localEdit?.id == id, !deferredCommit else {
            deferredCommit = false
            invalidateHistory(); return .failed
        }
        settleLocalEdit(input, pending, attempt: 0)
        return .applied
    }

    private func settleLocalEdit(_ input: IMKTextInput, _ pending: PendingLocalEdit, attempt: Int) {
        let token = pending.session
        func uninterrupted() -> Bool {
            current(token) && localEdit?.id == pending.id &&
                dispatchRevision == pending.dispatchRevision && historyRevision == pending.historyRevision
        }
        guard uninterrupted() else { return }
        var invalid = false
        let first = localObservation(input, token, range: pending.range,
                                     allowedCarets: [pending.caret, pending.before.selected.location],
                                     onInvalid: { invalid = true })
        guard uninterrupted() else { return }
        let second = localObservation(input, token, range: pending.range,
                                     allowedCarets: [pending.caret, pending.before.selected.location],
                                     onInvalid: { invalid = true })
        guard uninterrupted() else { return }
        if invalid { invalidateHistory(); return }
        for observed in [first, second].compactMap({ $0 }) {
            let issued = observed.text.utf16.elementsEqual(pending.expected.utf16) &&
                observed.selected.native == NSRange(location: pending.caret, length: 0)
            // Each positive read must itself be compatible with the immutable old echo
            // or issued result. A later old getter can NEVER erase a foreign observation.
            // A larger new window has no independently known old suffix: fail closed.
            let old = pending.range.location == pending.before.range.location &&
                pending.range.length <= pending.before.range.length &&
                observed.selected == pending.before.selected &&
                observed.text.utf16.elementsEqual(pending.before.text.utf16.prefix(pending.range.length))
            if !issued && !old { invalidateHistory(); return }
        }
        if let first = first, let second = second, first.matches(second),
           first.text.utf16.elementsEqual(pending.expected.utf16),
           first.selected.native == NSRange(location: pending.caret, length: 0) {
            let ack = recent(["type": "local_ack", "id": pending.id, "observation": first.json])
            guard uninterrupted() else { return }
            localEdit = nil
            if ack?.status != "accepted" { invalidateHistory() }
        } else if attempt < 2 {
            scheduleReconversionRead(after: attempt == 0 ? 0.050 : 0.150) { [weak self] in
                self?.settleLocalEdit(input, pending, attempt: attempt + 1)
            }
        } else {
            _ = recent(["type": "local_ack", "id": pending.id, "observation": NSNull()])
            if uninterrupted() { invalidateHistory() }
        }
    }

    private enum HistoricalResult { case none, applied, failed }

    private func historical(_ action: String, _ input: IMKTextInput, allowLocal: Bool = false) -> HistoricalResult {
        let wasOpen = historicalOpen
        guard let token = session(input), current(token) else { return wasOpen ? .failed : .none }
        let revision = historyRevision
        let dispatch = dispatchRevision
        var unavailableExtent = false
        // Both explicit entry points may fall back to the core's exact adjacent
        // correction. An unavailable extent cannot authorize a historical edit.
        let opening = !wasOpen && historicalOwnership == nil && (action == "open" || action == "cycle")
        let observedBefore: RecentSnapshot?
        if opening {
            observedBefore = snapshot(input, token, onUnavailableExtent: { unavailableExtent = true })
        } else {
            observedBefore = historicalSnapshot(input, token)
        }
        guard current(token), historyRevision == revision, dispatchRevision == dispatch else { return .failed }
        guard let before = observedBefore else {
            if opening, unavailableExtent {
                if allowLocal { return localCycle(input, token) }
                // No historical operation started. Retire only its provenance;
                // the core still validates the exact adjacent text and caret.
                invalidateHistory()
                return .none
            }
            discard(token)
            return wasOpen ? .failed : .none
        }
        dispatchRevision &+= 1
        guard let proposal = recent(["type": "prepare", "action": action, "snapshot": before.json]) else {
            discard(token); return .failed
        }
        if proposal.status == "none" || proposal.status == "disabled" { return .none }
        if proposal.status == "rejected" {
            // A policy refusal is not lost ownership. In particular a following held-left/right-tap gesture
            // must still be able to open the same unchanged occurrence.
            if !historicalOpen && proposal.reason == "escape_to_app" { return .none }
            let wasOpen = historicalOpen
            discard(token)
            return wasOpen ? .failed : .none
        }
        guard proposal.status == "edit", let id = proposal.id, let text = proposal.text,
              let range = proposal.range?.native, let edit = proposal.action,
              (edit == "mark" || edit == "insert"), text.utf16.count <= 1024,
              range.location <= before.documentLength,
              range.length <= before.documentLength - range.location,
              text.utf16.count < NSNotFound - range.location,
              proposal.caret == range.location + text.utf16.count else {
            discard(token); return .failed
        }
        let preparedDispatch = dispatchRevision
        let observedCheck = historicalSnapshot(input, token)
        // A reentrant dispatch can supersede this proposal without changing clients.
        // Cancel only its receipt: stale IDs cannot clear a newer core/native operation.
        guard current(token) else { return .failed }
        guard historyRevision == revision, dispatchRevision == preparedDispatch else {
            let cancelled = recent(["type": "ack", "id": id, "snapshot": NSNull()])
            if cancelled?.status == "rejected", cancelled?.reason == "postflight_mismatch" {
                historicalOpen = false
                historicalOwnership = nil
            }
            return .failed
        }
        guard let checked = observedCheck,
              checked.documentLength == before.documentLength,
              checked.selected == before.selected, checked.marked == before.marked,
              checked.start == before.start, checked.text.utf16.elementsEqual(before.text.utf16) else {
            discard(token); return .failed
        }
        // Take ownership before callbacks. A pending proposal is not an acknowledged
        // composition and cannot authorize a nested edit or survive a generation change.
        let pending = PendingHistoricalEdit(session: token, id: id, range: range, text: text, before: before)
        historicalOwnership = nil
        applying = true
        deferredCommit = false
        composition.reset()
        if edit == "mark" {
            input.setMarkedText(markedText(pending.text), selectionRange: NSRange(location: pending.text.utf16.count, length: 0), replacementRange: pending.range)
        } else {
            historicalOpen = false
            input.insertText(pending.text, replacementRange: pending.range)
        }
        guard current(pending.session) else { return .failed }
        let observed = snapshot(input, token, ignoringMark: edit == "mark")
        guard current(pending.session) else { return .failed }
        let after: RecentSnapshot?
        let issued = NSRange(location: pending.range.location, length: pending.text.utf16.count)
        if let observed = observed,
           pending.before.validatesReplacement(of: pending.range, with: pending.text, after: observed) {
            // Substitute only after authoritative text/caret/length/outside verification.
            // Insert settlement still requires independently observed raw-mark absence.
            after = edit == "mark" ? observed.withOwnedMark(issued) : (observed.marked == nil ? observed : nil)
        } else {
            after = nil
        }
        let ack = recent(["type": "ack", "id": pending.id, "snapshot": after.map { $0.json as Any } ?? NSNull()])
        guard current(pending.session) else { return .failed }
        let commit = deferredCommit
        deferredCommit = false
        applying = false
        guard ack?.status == "accepted", let after = after else { discard(token); return .failed }
        historicalOpen = edit == "mark"
        if historicalOpen {
            historicalOwnership = HistoricalOwnership(session: pending.session, id: pending.id,
                                                      range: issued, text: pending.text, snapshot: after)
        }
        if commit && historicalOpen {
            return historical("confirm", input)
        }
        return .applied
    }

    /// Plain NSString marks receive IMK's default selected whole-string highlight.
    /// Explicit underline attributes retain the requested collapsed caret across IPC.
    private func markedText(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue])
    }

    /// Ordinary M/I/B stays separate: it is never a historical replacement fallback.
    private func run(_ reply: UnsafeMutablePointer<CChar>?, _ input: IMKTextInput, _ token: Session) -> Bool {
        guard let reply = reply else { return false }
        defer { ts_string_free(reply) }
        let out = String(cString: reply)
        let consumed = out.hasPrefix("1")
        guard current(token) else { return consumed }
        applying = true
        deferredCommit = false
        var deleting = 0
        for op in out.dropFirst().split(separator: "\u{1}", omittingEmptySubsequences: true) {
            guard current(token) else { return consumed }
            let text = String(op.dropFirst())
            switch op.first {
            case "M":
                let start: Int?
                if composition.markedText != nil {
                    start = composition.start
                } else {
                    guard let access = hasAccess(input, token) else { return consumed }
                    if access {
                        let selected = input.selectedRange()
                        guard current(token) else { return consumed }
                        let marked = input.markedRange()
                        guard current(token) else { return consumed }
                        start = InputTextContext(selected: selected, marked: marked).replacementStart
                    } else {
                        start = nil
                    }
                }
                guard current(token) else { return consumed }
                composition.mark(text, at: start)
                input.setMarkedText(markedText(text), selectionRange: NSRange(location: text.utf16.count, length: 0), replacementRange: noRange)
            case "B": deleting = Int(text) ?? 0
            case "I":
                var range = noRange
                if deleting > 0 {
                    let selected = input.selectedRange()
                    guard current(token) else { return consumed }
                    let marked = input.markedRange()
                    guard current(token) else { return consumed }
                    let context = InputTextContext(selected: selected, marked: marked)
                    range = context.deleting(deleting) ?? noRange
                    deleting = 0
                }
                guard current(token) else { return consumed }
                composition.reset()
                input.insertText(text, replacementRange: range)
                if current(token) {
                    // An immediate flip already includes its delimiter and starts at boundary.
                    let capture = recent(["type": "capture"])
                    if capture?.status == "capture" {
                        _ = acknowledgeCapture(input, boundary: capture?.stage == "boundary", token: token)
                    }
                }
            default: break
            }
        }
        guard current(token) else { return consumed }
        let commit = deferredCommit && composition.markedText != nil
        deferredCommit = false
        applying = false
        if commit { commitComposition(input) }
        return consumed
    }
}
