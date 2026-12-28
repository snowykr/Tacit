import Cocoa
import ApplicationServices
import Carbon.HIToolbox

/// Read-only, document-relative UTF-16 access to one original committed-text field.
protocol CommittedTextReader: AnyObject {
    func selectedRange() -> NSRange?
    func string(in range: NSRange) -> String?
}

/// One monotonic deadline across capture, binding and all reads in a synchronous callback.
/// Reentrant IMK callbacks must not refresh it. Timers start a separate operation.
enum AXReadBudget {
    @TaskLocal private static var deadline: TimeInterval?

    static func withBudget<T>(now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                              _ body: () -> T) -> T {
        if deadline != nil { return body() }
        return $deadline.withValue(now + 0.080, operation: body)
    }

    static func timeout(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Float? {
        guard let deadline = deadline, deadline - now >= 0.001 else { return nil }
        return Float(min(0.020, deadline - now))
    }
}

/// AX is only a bounded read witness. Native writes remain the controller's IMK work.
final class AXCommittedTextReader: CommittedTextReader {
    private static func allowMessage(_ element: AXUIElement) -> Bool {
        guard let timeout = AXReadBudget.timeout() else { return false }
        return AXUIElementSetMessagingTimeout(element, timeout) == .success
    }
    private let element: AXUIElement
    private let application: NSRunningApplication
    private let pid: pid_t
    private let bundle: String

    private init(element: AXUIElement, application: NSRunningApplication, bundle: String) {
        self.element = element
        self.application = application
        pid = application.processIdentifier
        self.bundle = bundle
    }

    /// Captures identity/capabilities only, without reading any selection or text.
    static func capture(expectedBundle: String) -> AXCommittedTextReader? {
        guard AXReadBudget.timeout() != nil, !expectedBundle.isEmpty, AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return nil }
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: expectedBundle)
            .filter { !$0.isTerminated }
        guard applications.count == 1, let application = applications.first,
              application.processIdentifier > 0, application.bundleIdentifier == expectedBundle,
              let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier == application.processIdentifier,
              frontmost.bundleIdentifier == expectedBundle,
              let element = focusedElement(pid: application.processIdentifier) else { return nil }
        let reader = AXCommittedTextReader(element: element, application: application, bundle: expectedBundle)
        return reader.hasCapabilities() && reader.isCurrent() ? reader : nil
    }

    func selectedRange() -> NSRange? {
        guard isCurrent(), let value = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
              let range = Self.selection(from: value), isCurrent() else { return nil }
        return range
    }

    func string(in range: NSRange) -> String? {
        guard RecentRange(range) != nil, range.length <= 4098, isCurrent() else { return nil }
        var requested = CFRange(location: range.location, length: range.length)
        guard let parameter = AXValueCreate(.cfRange, &requested) else { return nil }
        var value: CFTypeRef?
        guard Self.allowMessage(element),
              AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                        parameter, &value) == .success,
              let value = value, let text = Self.text(from: value, in: range),
              isCurrent() else { return nil }
        return text
    }

    // Pure decoders are also exercised without querying AX or TCC in unit tests.
    static func selection(from value: CFTypeRef) -> NSRange? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        let native = NSRange(location: range.location, length: range.length)
        return RecentRange(native) == nil ? nil : native
    }

    static func text(from value: CFTypeRef, in range: NSRange) -> String? {
        guard RecentRange(range) != nil, range.length <= 4098,
              CFGetTypeID(value) == CFStringGetTypeID(), let text = value as? String,
              text.utf16.count == range.length else { return nil }
        return text
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard allowMessage(element),
              AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func focusedElement(pid: pid_t) -> AXUIElement? {
        guard pid > 0 else { return nil }
        let root = AXUIElementCreateApplication(pid)
        guard let value = attribute(kAXFocusedUIElementAttribute, of: root),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func booleanAttribute(_ name: String) -> Bool {
        guard let value = Self.attribute(name, of: element),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return CFBooleanGetValue((value as! CFBoolean))
    }

    private func applicationIsCurrent() -> Bool {
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .filter { !$0.isTerminated }
        guard !application.isTerminated, application.processIdentifier == pid,
              application.bundleIdentifier == bundle, applications.count == 1,
              applications.first?.processIdentifier == pid,
              let frontmost = NSWorkspace.shared.frontmostApplication,
              !frontmost.isTerminated, frontmost.processIdentifier == pid,
              frontmost.bundleIdentifier == bundle else { return false }
        return true
    }

    private func isCurrent() -> Bool {
        guard AXReadBudget.timeout() != nil, AXIsProcessTrusted(), !IsSecureEventInputEnabled(), applicationIsCurrent() else { return false }
        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success, elementPID == pid,
              let focused = Self.focusedElement(pid: pid), CFEqual(element, focused),
              let roleValue = Self.attribute(kAXRoleAttribute, of: element),
              CFGetTypeID(roleValue) == CFStringGetTypeID(), let role = roleValue as? String,
              role == kAXTextFieldRole || role == kAXTextAreaRole,
              booleanAttribute(kAXEnabledAttribute), booleanAttribute(kAXFocusedAttribute) else { return false }
        var subrole: CFTypeRef?
        guard Self.allowMessage(element) else { return false }
        let subroleResult = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        if subroleResult == .success {
            guard let subrole = subrole, CFGetTypeID(subrole) == CFStringGetTypeID(),
                  let name = subrole as? String, name != kAXSecureTextFieldSubrole else { return false }
        } else if subroleResult != .attributeUnsupported && subroleResult != .noValue {
            return false
        }
        guard let stillFocused = Self.focusedElement(pid: pid), CFEqual(element, stillFocused),
              AXUIElementGetPid(stillFocused, &elementPID) == .success, elementPID == pid,
              applicationIsCurrent(), AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              AXReadBudget.timeout() != nil else { return false }
        return true
    }

    private func hasCapabilities() -> Bool {
        var attributes: CFArray?
        var parameterized: CFArray?
        var selectionSettable: DarwinBoolean = false
        guard Self.allowMessage(element), AXUIElementCopyAttributeNames(element, &attributes) == .success,
              let names = attributes as? [String], names.contains(kAXSelectedTextRangeAttribute),
              Self.allowMessage(element), AXUIElementCopyParameterizedAttributeNames(element, &parameterized) == .success,
              let parameters = parameterized as? [String], parameters.contains(kAXStringForRangeParameterizedAttribute),
              Self.allowMessage(element), AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString,
                                            &selectionSettable) == .success, selectionSettable.boolValue else { return false }
        // Settable-selection metadata is not write permission or IMK/AX coordinate agreement.
        return true
    }
}

/// The start is a document-relative UTF-16 offset, or nil when its identity is unknown.
struct InputContext {
    let text: String?
    let start: Int?

    var bridgeStart: Int64 { start.map(Int64.init) ?? -1 }
}

/// The adapter owns the marked text it sends; clients need not echo it back consistently.
struct InputComposition {
    private(set) var markedText: String?
    private(set) var start: Int?

    mutating func mark(_ text: String, at start: Int?) {
        markedText = text.isEmpty ? nil : text
        self.start = text.isEmpty ? nil : start
    }

    mutating func reset() {
        markedText = nil
        start = nil
    }

    mutating func takeMarkedText() -> String? {
        let text = markedText
        reset()
        return text
    }

    func context(_ readDocument: () -> InputContext) -> InputContext {
        // The core already owns this composition. Reading its echo can produce stale text,
        // unrelated text, or composition-relative selection coordinates in desktop clients.
        guard markedText == nil else { return InputContext(text: nil, start: start) }
        return readDocument()
    }
}

/// Document-relative context ending with the entire active composition, not its selection start.
struct InputTextContext {
    private let selected: NSRange
    private let marked: NSRange

    init(selected: NSRange, marked: NSRange) {
        self.selected = selected
        self.marked = marked
    }

    private func isValid(_ range: NSRange) -> Bool {
        range.location >= 0 && range.location < NSNotFound &&
            range.length >= 0 && range.length < NSNotFound - range.location
    }

    private var activeMark: NSRange? {
        guard isValid(selected), isValid(marked), marked.length > 0,
              selected.location >= marked.location,
              NSMaxRange(selected) <= NSMaxRange(marked) else { return nil }
        return marked
    }

    /// Native setMarkedText replaces the existing mark, or the current selection.
    var replacementStart: Int? {
        if isValid(marked), marked.length > 0 { return marked.location }
        return isValid(selected) ? selected.location : nil
    }

    var end: Int? {
        guard isValid(selected) else { return nil }
        return activeMark.map { NSMaxRange($0) } ?? selected.location
    }

    var range: NSRange? {
        guard let end = end else { return nil }
        var start = max(0, end - 64)
        // Preserve a containing native mark even beyond the usual look-behind.
        if let marked = activeMark { start = min(start, marked.location) }
        return NSRange(location: start, length: end - start)
    }

    /// Missing or partial document reads are unavailable context, never an empty document.
    func read(_ substring: (NSRange) -> String?) -> String? {
        guard let range = range else { return nil }
        if range.length == 0 { return "" }
        guard let text = substring(range), text.utf16.count == range.length else { return nil }
        return text
    }

    func context(_ substring: (NSRange) -> String?) -> InputContext {
        let text = read(substring)
        // With no external text, the bridge's empty composition starts at the caret.
        return InputContext(text: text, start: text == nil ? end : range?.location)
    }

    func deleting(_ count: Int) -> NSRange? {
        guard count > 0, let end = end else { return nil }
        let length = min(count, end)
        return NSRange(location: end - length, length: length)
    }
}

/// The historical wire uses checked document-relative UTF-16 coordinates only.
struct RecentRange: Codable, Equatable {
    let location: Int
    let length: Int

    init?(_ range: NSRange) {
        guard range.location >= 0, range.location < NSNotFound,
              range.length >= 0, range.length < NSNotFound - range.location else { return nil }
        location = range.location
        length = range.length
    }

    var native: NSRange? {
        guard location >= 0, location < NSNotFound, length >= 0,
              length < NSNotFound - location else { return nil }
        return NSRange(location: location, length: length)
    }

    var json: [String: Any] { ["location": location, "length": length] }

    /// NSTextView can report a valid empty mark at the caret after composition ends.
    /// This is absent, not an active historical mark. Check document bounds when known.
    static func isAbsentMark(_ range: NSRange, documentLength: Int? = nil) -> Bool {
        if range.location == NSNotFound {
            return range.length == 0 || range.length == NSNotFound
        }
        guard let _ = RecentRange(range), range.length == 0 else { return false }
        return documentLength.map { range.location <= $0 } ?? true
    }
}

/// Exact local readback. Its range is an observed window, NOT a document length.
/// Both witnesses are supplied/checked by core; a short read never establishes an edge.
struct LocalObservation: Equatable {
    let range: RecentRange
    let text: String
    let selected: RecentRange

    var json: [String: Any] {
        ["range": range.json, "text": text, "selected": selected.json, "marked": NSNull()]
    }

    func matches(_ other: LocalObservation) -> Bool {
        range == other.range && selected == other.selected && text.utf16.elementsEqual(other.text.utf16)
    }

    static func read(range: NSRange, selected: NSRange, marked: NSRange,
                     substring: (NSRange, inout NSRange) -> String?) -> LocalObservation? {
        guard let requested = RecentRange(range), range.length > 0, range.length <= 4098,
              let selection = RecentRange(selected), selected.length == 0,
              selected.location >= range.location, selected.location <= NSMaxRange(range),
              RecentRange.isAbsentMark(marked) else { return nil }
        var actual = NSRange(location: NSNotFound, length: NSNotFound)
        guard let text = substring(range, &actual), actual == range,
              text.utf16.count == range.length else { return nil }
        let units = Array(text.utf16)
        let offset = selected.location - range.location
        guard offset == units.count || !(0xDC00...0xDFFF).contains(units[offset]) else { return nil }
        return LocalObservation(range: requested, text: text, selected: selection)
    }
}

struct RecentSnapshot: Equatable {
    let documentLength: Int
    let start: Int
    let text: String
    let selected: RecentRange
    let marked: RecentRange?

    var json: [String: Any] {
        ["document_length": documentLength, "start": start, "text": text,
         "selected": selected.json, "marked": marked.map { $0.json as Any } ?? NSNull()]
    }

    /// Validate the issued word replacement before attaching any logical owned mark.
    /// Only the common bounded outside context is observable; never infer an origin.
    func validatesReplacement(of range: NSRange, with replacement: String,
                              after: RecentSnapshot) -> Bool {
        let length = replacement.utf16.count
        guard let _ = RecentRange(range), range.length > 0, length > 0, length <= 1024,
              range.location <= documentLength,
              range.length <= documentLength - range.location else { return false }
        let (expectedLength, lengthOverflow) = (documentLength - range.length).addingReportingOverflow(length)
        let (caret, caretOverflow) = range.location.addingReportingOverflow(length)
        guard !lengthOverflow, !caretOverflow, expectedLength < NSNotFound, caret < NSNotFound,
              after.documentLength == expectedLength,
              after.selected.native == NSRange(location: caret, length: 0) else { return false }
        let beforeUnits = Array(text.utf16)
        let afterUnits = Array(after.text.utf16)
        func slice(_ units: [UInt16], start: Int, range: NSRange) -> ArraySlice<UInt16>? {
            guard let _ = RecentRange(range), range.location >= start else { return nil }
            let a = range.location - start
            guard a <= units.count, range.length <= units.count - a else { return nil }
            let b = a + range.length
            guard (a == units.count || !(0xDC00...0xDFFF).contains(units[a])),
                  (b == units.count || !(0xDC00...0xDFFF).contains(units[b])) else { return nil }
            return units[a..<b]
        }
        let result = NSRange(location: range.location, length: length)
        guard let actualWord = slice(afterUnits, start: after.start, range: result),
              actualWord.elementsEqual(replacement.utf16) else { return false }
        let prefixStart = max(start, after.start)
        guard prefixStart <= range.location else { return false }
        let prefix = NSRange(location: prefixStart, length: range.location - prefixStart)
        let (beforeEnd, beforeOverflow) = start.addingReportingOverflow(beforeUnits.count)
        let (afterEnd, afterOverflow) = after.start.addingReportingOverflow(afterUnits.count)
        let delta = length - range.length
        let (translatedEnd, translationOverflow) = afterEnd.subtractingReportingOverflow(delta)
        guard !beforeOverflow, !afterOverflow, !translationOverflow else { return false }
        let oldEnd = NSMaxRange(range)
        let suffixEnd = min(beforeEnd, translatedEnd)
        guard suffixEnd >= oldEnd else { return false }
        let suffix = NSRange(location: oldEnd, length: suffixEnd - oldEnd)
        let translated = NSRange(location: caret, length: suffix.length)
        guard let beforePrefix = slice(beforeUnits, start: start, range: prefix),
              let afterPrefix = slice(afterUnits, start: after.start, range: prefix),
              beforePrefix.elementsEqual(afterPrefix),
              let beforeSuffix = slice(beforeUnits, start: start, range: suffix),
              let afterSuffix = slice(afterUnits, start: after.start, range: translated),
              beforeSuffix.elementsEqual(afterSuffix) else { return false }
        return (range.location == 0 || prefix.length > 0) &&
            (oldEnd == documentLength || suffix.length > 0)
    }

    /// This is a verified controller-owned logical composition, not a proxy mark echo.
    func withOwnedMark(_ range: NSRange) -> RecentSnapshot? {
        guard let mark = RecentRange(range), range.length > 0,
              range.location <= documentLength,
              range.length <= documentLength - range.location else { return nil }
        return RecentSnapshot(documentLength: documentLength, start: start, text: text,
                              selected: selected, marked: mark)
    }

    /// Accept only exact reads, or the single-unit expansion required at surrogate edges.
    /// Never reinterpret a partial read as the requested document window.
    static func read(documentLength: Int, selected: NSRange, marked: NSRange,
                     substring: (NSRange, inout NSRange) -> String?) -> RecentSnapshot? {
        guard documentLength >= 0, documentLength < NSNotFound,
              let selection = RecentRange(selected), NSMaxRange(selected) <= documentLength else { return nil }
        let mark: RecentRange?
        if RecentRange.isAbsentMark(marked, documentLength: documentLength) {
            mark = nil
        } else {
            guard let valid = RecentRange(marked), marked.length > 0,
                  NSMaxRange(marked) <= documentLength else { return nil }
            mark = valid
        }
        let start = max(0, selected.location - 2048)
        let end = selected.location + min(2048, documentLength - selected.location)
        let requested = NSRange(location: start, length: end - start)
        var actual = NSRange(location: NSNotFound, length: NSNotFound)
        guard let text = substring(requested, &actual), let _ = RecentRange(actual),
              actual.location <= start, start - actual.location <= 1,
              NSMaxRange(actual) >= end, NSMaxRange(actual) - end <= 1,
              NSMaxRange(actual) <= documentLength, actual.length <= 4098,
              text.utf16.count == actual.length else { return nil }
        let units = Array(text.utf16)
        if actual.location != start {
            guard units.count >= 2, (0xD800...0xDBFF).contains(units[0]),
                  (0xDC00...0xDFFF).contains(units[1]) else { return nil }
        }
        if NSMaxRange(actual) != end {
            guard units.count >= 2, (0xD800...0xDBFF).contains(units[units.count - 2]),
                  (0xDC00...0xDFFF).contains(units[units.count - 1]) else { return nil }
        }
        func contains(_ range: NSRange) -> Bool {
            guard range.location >= actual.location, NSMaxRange(range) <= NSMaxRange(actual) else { return false }
            let a = range.location - actual.location
            let b = NSMaxRange(range) - actual.location
            return (a == 0 || a == units.count || !(0xDC00...0xDFFF).contains(units[a])) &&
                (b == 0 || b == units.count || !(0xDC00...0xDFFF).contains(units[b]))
        }
        guard contains(selected) else { return nil }
        if let mark = mark {
            guard let native = mark.native, contains(native) else { return nil }
        }
        return RecentSnapshot(documentLength: documentLength, start: actual.location,
                              text: text, selected: selection, marked: mark)
    }
}
