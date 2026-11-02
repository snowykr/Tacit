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
        cancel()
        if advanceClock(event.timestamp), event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            phase = .idle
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
    private var heldShift = HeldShiftGesture()

    deinit {
        if let ime = ime { ts_free(ime) }
    }

    private struct Session {
        let owner: ObjectIdentifier
        let generation: UInt64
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
        if event.type == .flagsChanged {
            if applying { heldShift.suppress(event); return false }
            if heldShift.update(event), current(token) { dispatchCycle(input, token) }
            return false // The host always receives its original modifier event.
        }
        if applying { heldShift.suppress(event) }
        else { heldShift.keyDown(event) }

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
        let navigation = [UInt16(123), 124, 125, 126, 115, 119, 116, 121].contains(event.keyCode)
        let shortcuts = navigation ? mods.subtracting(.function) : mods
        if kind == .delete || (kind == .other && !navigation) || !shortcuts.isEmpty {
            invalidateHistory()
        }
        guard current(token) else { return false }
        dispatchRevision &+= 1
        return run(ts_key(ime, kind.rawValue, scalar, before.text, before.bridgeStart), input, token)
    }

    /// The same Cycle command owns current composition and historical transactions.
    /// A fresh right press after the left-hold threshold reaches this dispatcher.
    private func dispatchCycle(_ input: IMKTextInput, _ token: Session) {
        guard let ime = ime, current(token) else { return }
        if boundaryPending, !acknowledgeCapture(input, boundary: true, token: token) {
            if current(token) { heldShift.cancel() }
            return
        }
        guard current(token) else { return }
        if historicalOpen {
            if historical("cycle", input) == .failed, current(token) { heldShift.cancel() }
            return
        }
        if composition.markedText == nil {
            switch historical("cycle", input) {
            case .applied: return
            case .failed:
                if current(token) { heldShift.cancel() }
                return
            case .none: break
            }
        }
        // Preserve the existing adjacent-window cycle when no historical target applies.
        // The core still requires its exact committed text and caret; no target is a no-op.
        guard current(token) else { return }
        guard let before = textBeforeCaret(input, token), current(token) else {
            if current(token) { heldShift.cancel() }
            return
        }
        dispatchRevision &+= 1
        _ = run(ts_key(ime, Kind.cycle.rawValue, 0, before.text, before.bridgeStart), input, token)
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

    private func invalidateHistory() {
        dispatchRevision &+= 1
        historyRevision &+= 1
        historicalOwnership = nil
        historicalOpen = false
        boundaryPending = false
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
        deferredCommit = false
        applying = false
        if let ime = ime { ts_discard(ime) }
    }

    private func snapshot(_ input: IMKTextInput, _ token: Session,
                          ignoringMark: Bool = false) -> RecentSnapshot? {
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
        func uninterrupted() -> Bool { current(token) && dispatchRevision == revision }
        guard uninterrupted() else { return false }
        guard let capture = recent(["type": "capture"]) else { discard(token); return false }
        guard capture.status == "capture" else { boundaryPending = false; return true }
        guard let id = capture.id, let stage = capture.stage, let word = capture.text,
              let delimiter = capture.boundary, let range = capture.range?.native,
              (stage == "boundary") == boundary else { return true }
        boundaryPending = false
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
        let observation: [String: Any]?
        if let text = text, actual == requested, text == word + (boundary ? delimiter : ""),
           selected == NSRange(location: NSMaxRange(requested), length: 0),
           RecentRange.isAbsentMark(marked),
           let selection = RecentRange(selected),
           let observed = RecentRange(actual) {
            observation = ["range": observed.json, "text": text, "selected": selection.json, "marked": NSNull()]
        } else {
            observation = nil
        }
        guard uninterrupted() else { return false }
        let reply = recent(["type": "capture_ack", "id": id, "stage": stage,
                            "observation": observation.map { $0 as Any } ?? NSNull()])
        guard reply?.status == "accepted" else {
            // Navigation before the next event cannot acknowledge this pending occurrence,
            // but does not destroy older, already acknowledged occurrences. Core removes
            // only this unacknowledged capture. Changed text/access remains an anomaly.
            if boundary, reply?.status == "rejected", text == word + delimiter,
               actual == requested, RecentRange.isAbsentMark(marked),
               let _ = RecentRange(selected), selected.length == 0 { return true }
            discard(token)
            return false
        }
        boundaryPending = stage == "word" && !delimiter.isEmpty
        return true
    }

    private enum HistoricalResult { case none, applied, failed }

    private func historical(_ action: String, _ input: IMKTextInput) -> HistoricalResult {
        let wasOpen = historicalOpen
        guard let token = session(input), current(token) else { return wasOpen ? .failed : .none }
        let revision = historyRevision
        let dispatch = dispatchRevision
        let observedBefore = historicalSnapshot(input, token)
        guard current(token), historyRevision == revision, dispatchRevision == dispatch else { return .failed }
        guard let before = observedBefore else {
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
