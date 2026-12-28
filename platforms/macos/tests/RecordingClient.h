#import <Cocoa/Cocoa.h>
#import <InputMethodKit/InputMethodKit.h>
#import "../../ffi/tacit.h"

NS_ASSUME_NONNULL_BEGIN

/// Strict IMKTextInput client used by ControllerTests. The default is in-memory.
@interface RecordingClient : NSProxy <IMKTextInput>

- (instancetype)initWithText:(NSString *)text;
/// Owns a disposable NSTextView (no window, file, or installed input source).
/// Initialization and all document operations require the NSApplication main thread.
/// Reads and mutations use the view's real document-relative AppKit mechanics.
- (instancetype)initWithTextViewText:(NSString *)text NS_SWIFT_NAME(init(textViewText:));

@property(nonatomic, copy, readonly) NSString *documentText;
@property(nonatomic, readonly) NSRange nativeMarkedRange;
@property(nonatomic, readonly) NSRange nativeSelection;
@property(nonatomic, readonly) NSUInteger selectionReadCount;
@property(nonatomic, readonly) NSUInteger markedRangeReadCount;
@property(nonatomic, readonly) NSUInteger substringReadCount;
@property(nonatomic, readonly) NSUInteger lengthReadCount;
@property(nonatomic, readonly) NSUInteger stringFromRangeReadCount;
@property(nonatomic, readonly) NSRange lastSubstringRange;
@property(nonatomic, readonly) NSUInteger setMarkedTextCallCount;
@property(nonatomic, readonly) NSUInteger insertTextCallCount;

/// Makes native coordinates unavailable while retaining the client's real internal caret/mark.
- (void)setCoordinatesUnavailable:(BOOL)unavailable;
/// Opts into document-relative marked/selection ranges and exact document read echoes.
/// The default remains the hostile ordinary-composition fixture. NSTextView mode
/// always uses real document-relative ranges, regardless of this toggle.
- (void)setConformingRangeReadEchoes:(BOOL)conforming;
/// Defaults to YES. When NO, document support is denied, length is unavailable,
/// and document substring reads return nil. Internal contents/caret remain intact.
- (void)setDocumentAccessSupported:(BOOL)supported NS_SWIFT_NAME(setDocumentAccessSupported(_:));
/// Silently rejects calls with an explicit replacement range, counting the attempt.
/// Ordinary NSNotFound replacement calls are unaffected. Both default to NO.
- (void)setIgnoreRangedMarkedText:(BOOL)ignore NS_SWIFT_NAME(setIgnoreRangedMarkedText(_:));
- (void)setIgnoreRangedInsertText:(BOOL)ignore NS_SWIFT_NAME(setIgnoreRangedInsertText(_:));
/// Corrupts only the returned actualRange, leaving the returned string unchanged.
- (void)setWrongActualRange:(BOOL)wrong NS_SWIFT_NAME(setWrongActualRange(_:));
/// Returns one fewer UTF-16 unit for nonempty reads, with that shortened actualRange.
- (void)setPartialDocumentReads:(BOOL)partial NS_SWIFT_NAME(setPartialDocumentReads(_:));
/// Reproduces the live IMK bridge's default whole-string selection for plain marks.
/// Attributed marks retain their explicit selection range.
- (void)setPlainMarkedTextSelectsWholeString:(BOOL)enabled NS_SWIFT_NAME(setPlainMarkedTextSelectsWholeString(_:));
/// Offsets only an active NSTextView mark's proxy echo by +1 UTF-16 unit.
/// The real native mark, document, selection, reads and mutations are unchanged.
/// Inactive marks and the default ordinary fixture are unaffected. Defaults to NO.
- (void)setOffsetActiveProxyMarkedRange:(BOOL)enabled NS_SWIFT_NAME(setOffsetActiveProxyMarkedRange(_:));
/// Moves an explicit marked-text replacement target by +1 in the actual host.
/// Unlike the proxy echo toggle, this changes real text/mark/caret. Defaults to NO.
- (void)setMisplaceRangedMarkedText:(BOOL)enabled NS_SWIFT_NAME(setMisplaceRangedMarkedText(_:));
/// Selects the entire actual mark after marking, independently of proxy echoes.
/// Used with a nonempty mark to violate the requested collapsed caret. Defaults to NO.
- (void)setWrongMarkedTextSelection:(BOOL)enabled NS_SWIFT_NAME(setWrongMarkedTextSelection(_:));
/// Complete IMK document read contract. In conforming modes, unavailable/invalid
/// reads return nil and {NSNotFound, NSNotFound}. Substring counters include
/// stringFromRange calls. length is unavailable when coordinates/access are off.
- (NSInteger)length;
- (nullable NSString *)stringFromRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange NS_SWIFT_NAME(string(from:actualRange:));
- (nullable NSAttributedString *)attributedSubstringFromRange:(NSRange)range;
/// Simulates same-field caret/selection navigation without changing document contents.
- (void)setSelection:(NSRange)selection;
/// Freezes protocol selection, length and substring reads without changing the
/// actual document/caret or host mutations. nil clears the snapshot; selection
/// is then ignored. Unavailable coordinates/access, partial reads and wrong
/// actualRange diagnostics still apply. Marked-range echoes remain unchanged.
- (void)setReadbackText:(nullable NSString *)text selection:(NSRange)selection NS_SWIFT_NAME(setReadbackText(_:selection:));
- (void)resetReadCounts;
- (void)setInsertTextCallback:(void (^ _Nullable)(void))callback;
/// Runs once on the next capability, identity, range, length, or substring read.
/// Cleared before invocation so activation during a read cannot recursively trigger it.
- (void)setReadCallback:(void (^ _Nullable)(void))callback NS_SWIFT_NAME(setReadCallback(_:));
/// Runs after a nonignored mark. Nested marks do not recursively invoke it.
- (void)setMarkedTextCallback:(void (^ _Nullable)(void))callback NS_SWIFT_NAME(setMarkedTextCallback(_:));

/// Simulates text inserted by the host after the input method returned false.
- (void)typeText:(NSString *)text;

@end

NS_ASSUME_NONNULL_END
