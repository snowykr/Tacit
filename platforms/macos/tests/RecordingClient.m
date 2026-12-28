#import "RecordingClient.h"

#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>

static NSRange RecordingNoRange(void) {
    return NSMakeRange(NSNotFound, NSNotFound);
}

static NSString *PlainText(id value) {
    if ([value isKindOfClass:[NSAttributedString class]]) {
        return [(NSAttributedString *)value string];
    }
    if ([value isKindOfClass:[NSString class]]) {
        return value;
    }
    fprintf(stderr, "RecordingClient received unsupported text value of class %s\n", object_getClassName(value));
    abort();
}

static void ValidateRange(NSRange range, NSUInteger length) {
    if (range.location > length || range.length > length - range.location) {
        fprintf(stderr, "RecordingClient received an out-of-bounds range\n");
        abort();
    }
}

@implementation RecordingClient {
    NSMutableString *_text;
    NSTextView *_textView;
    NSRange _nativeMarkedRange;
    NSRange _nativeSelection;
    NSString *_readbackText;
    NSRange _readbackSelection;
    NSRange _lastSubstringRange;
    NSUInteger _selectionReadCount;
    NSUInteger _markedRangeReadCount;
    NSUInteger _substringReadCount;
    NSUInteger _lengthReadCount;
    NSUInteger _stringFromRangeReadCount;
    NSUInteger _setMarkedTextCallCount;
    NSUInteger _insertTextCallCount;
    BOOL _coordinatesUnavailable;
    BOOL _conformingRangeReadEchoes;
    BOOL _documentAccessSupported;
    BOOL _ignoreRangedMarkedText;
    BOOL _ignoreRangedInsertText;
    BOOL _wrongActualRange;
    BOOL _partialDocumentReads;
    BOOL _plainMarkedTextSelectsWholeString;
    BOOL _offsetActiveProxyMarkedRange;
    BOOL _misplaceRangedMarkedText;
    BOOL _wrongMarkedTextSelection;
    BOOL _insideInsertCallback;
    BOOL _insideMarkedTextCallback;
    void (^_insertTextCallback)(void);
    void (^_markedTextCallback)(void);
    void (^_readCallback)(void);
}

- (instancetype)initWithText:(NSString *)text {
    _text = [text mutableCopy];
    _nativeMarkedRange = RecordingNoRange();
    _nativeSelection = NSMakeRange(_text.length, 0);
    _lastSubstringRange = RecordingNoRange();
    _documentAccessSupported = YES;
    return self;
}

- (instancetype)initWithTextViewText:(NSString *)text {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "RecordingClient NSTextView initialization requires the main thread\n");
        abort();
    }
    self = [self initWithText:text];
    [NSApplication sharedApplication];
    _textView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 640, 480)];
    _textView.richText = NO;
    _textView.allowsUndo = NO;
    _textView.automaticQuoteSubstitutionEnabled = NO;
    _textView.automaticDashSubstitutionEnabled = NO;
    _textView.automaticTextReplacementEnabled = NO;
    _textView.automaticSpellingCorrectionEnabled = NO;
    _textView.string = text;
    [_textView setSelectedRange:NSMakeRange(text.length, 0)];
    _text = nil;
    return self;
}

- (void)requireTextViewMainThread {
    if (_textView != nil && ![NSThread isMainThread]) {
        fprintf(stderr, "RecordingClient NSTextView operations require the main thread\n");
        abort();
    }
}

- (NSRange)nativeSelection {
    [self requireTextViewMainThread];
    return _textView != nil ? _textView.selectedRange : _nativeSelection;
}

- (BOOL)conformsToProtocol:(Protocol *)protocol {
    return protocol == @protocol(IMKTextInput) || [super conformsToProtocol:protocol];
}

- (BOOL)respondsToSelector:(SEL)selector {
    if (class_getInstanceMethod([RecordingClient class], selector) != NULL) {
        return YES;
    }
    struct objc_method_description required = protocol_getMethodDescription(@protocol(IMKTextInput), selector, YES, YES);
    struct objc_method_description optional = protocol_getMethodDescription(@protocol(IMKTextInput), selector, NO, YES);
    return required.name != NULL || optional.name != NULL;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    fprintf(stderr, "RecordingClient received unsupported invocation: %s\n", sel_getName(selector));
    abort();
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    fprintf(stderr, "RecordingClient received unsupported invocation: %s\n", sel_getName(invocation.selector));
    abort();
}

- (NSString *)documentText {
    [self requireTextViewMainThread];
    return _textView != nil ? [_textView.string copy] : [_text copy];
}

- (NSRange)nativeMarkedRange {
    [self requireTextViewMainThread];
    return _textView != nil ? _textView.markedRange : _nativeMarkedRange;
}

- (NSUInteger)selectionReadCount {
    return _selectionReadCount;
}

- (NSUInteger)markedRangeReadCount {
    return _markedRangeReadCount;
}

- (NSUInteger)substringReadCount {
    return _substringReadCount;
}

- (NSUInteger)lengthReadCount {
    return _lengthReadCount;
}

- (NSUInteger)stringFromRangeReadCount {
    return _stringFromRangeReadCount;
}

- (NSRange)lastSubstringRange {
    return _lastSubstringRange;
}

- (NSUInteger)setMarkedTextCallCount {
    return _setMarkedTextCallCount;
}

- (NSUInteger)insertTextCallCount {
    return _insertTextCallCount;
}

- (void)setCoordinatesUnavailable:(BOOL)unavailable {
    _coordinatesUnavailable = unavailable;
}

- (void)setConformingRangeReadEchoes:(BOOL)conforming {
    _conformingRangeReadEchoes = conforming;
}

- (void)setDocumentAccessSupported:(BOOL)supported {
    _documentAccessSupported = supported;
}

- (void)setIgnoreRangedMarkedText:(BOOL)ignore {
    _ignoreRangedMarkedText = ignore;
}

- (void)setIgnoreRangedInsertText:(BOOL)ignore {
    _ignoreRangedInsertText = ignore;
}

- (void)setWrongActualRange:(BOOL)wrong {
    _wrongActualRange = wrong;
}

- (void)setPartialDocumentReads:(BOOL)partial {
    _partialDocumentReads = partial;
}

- (void)setPlainMarkedTextSelectsWholeString:(BOOL)enabled {
    _plainMarkedTextSelectsWholeString = enabled;
}

- (void)setOffsetActiveProxyMarkedRange:(BOOL)enabled {
    _offsetActiveProxyMarkedRange = enabled;
}

- (void)setMisplaceRangedMarkedText:(BOOL)enabled {
    _misplaceRangedMarkedText = enabled;
}

- (void)setWrongMarkedTextSelection:(BOOL)enabled {
    _wrongMarkedTextSelection = enabled;
}

- (void)setSelection:(NSRange)selection {
    ValidateRange(selection, self.documentText.length);
    if (_textView != nil) {
        [_textView setSelectedRange:selection];
    } else {
        _nativeSelection = selection;
    }
}

- (void)setReadbackText:(NSString *)text selection:(NSRange)selection {
    if (text != nil) {
        ValidateRange(selection, text.length);
    }
    _readbackText = [text copy];
    _readbackSelection = selection;
}

- (void)resetReadCounts {
    _selectionReadCount = 0;
    _markedRangeReadCount = 0;
    _substringReadCount = 0;
    _lengthReadCount = 0;
    _stringFromRangeReadCount = 0;
    _lastSubstringRange = RecordingNoRange();
}

- (void)setInsertTextCallback:(void (^)(void))callback {
    _insertTextCallback = [callback copy];
}

- (void)setMarkedTextCallback:(void (^)(void))callback {
    _markedTextCallback = [callback copy];
}

- (void)setReadCallback:(void (^)(void))callback {
    _readCallback = [callback copy];
}

- (void)invokeReadCallback {
    void (^callback)(void) = _readCallback;
    _readCallback = nil;
    if (callback != nil) {
        callback();
    }
}

// This client is in-process, not an NSDistantObject with an IPC connection.
- (id)connectionForProxy {
    return nil;
}

- (NSString *)bundleIdentifier {
    [self invokeReadCallback];
    return @"org.tacit.tests.client";
}

- (NSRange)selectedRange {
    [self invokeReadCallback];
    [self requireTextViewMainThread];
    _selectionReadCount += 1;
    if (_coordinatesUnavailable) {
        return RecordingNoRange();
    }
    if (_readbackText != nil) {
        return _readbackSelection;
    }
    if (_textView != nil) {
        return _textView.selectedRange;
    }
    if (!_conformingRangeReadEchoes && _nativeMarkedRange.location != NSNotFound) {
        NSUInteger relative = _nativeSelection.location >= _nativeMarkedRange.location
            ? _nativeSelection.location - _nativeMarkedRange.location
            : 0;
        return NSMakeRange(relative, _nativeSelection.length);
    }
    return _nativeSelection;
}

- (NSRange)markedRange {
    [self invokeReadCallback];
    [self requireTextViewMainThread];
    _markedRangeReadCount += 1;
    if (_coordinatesUnavailable) {
        return RecordingNoRange();
    }
    if (_textView != nil) {
        NSRange mark = _textView.markedRange;
        if (_offsetActiveProxyMarkedRange && mark.location != NSNotFound && mark.length > 0) {
            mark.location += 1;
        }
        return mark;
    }
    if (_nativeMarkedRange.location == NSNotFound) {
        return RecordingNoRange();
    }
    return _conformingRangeReadEchoes ? _nativeMarkedRange : NSMakeRange(0, _nativeMarkedRange.length);
}

- (BOOL)supportsProperty:(TSMDocumentPropertyTag)property {
    [self invokeReadCallback];
    return property != kTSMDocumentSupportDocumentAccessPropertyTag || _documentAccessSupported;
}

- (NSAttributedString *)readSubstringFromRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    [self invokeReadCallback];
    [self requireTextViewMainThread];
    _substringReadCount += 1;
    _lastSubstringRange = range;
    if (actualRange != NULL) {
        *actualRange = RecordingNoRange();
    }
    if (_coordinatesUnavailable || !_documentAccessSupported) {
        return nil;
    }
    NSRange returnedRange = range;
    NSAttributedString *substring;
    if (_readbackText == nil && _textView == nil && !_conformingRangeReadEchoes && _nativeMarkedRange.location != NSNotFound) {
        substring = [[NSAttributedString alloc] initWithString:@"wrong host echo"];
    } else {
        NSString *text = _readbackText != nil ? _readbackText : self.documentText;
        NSUInteger length = text.length;
        if (range.location > length || range.length > length - range.location) {
            return nil;
        }
        if (_textView != nil && _readbackText == nil) {
            // NSTextView's NSTextInputClient read is the public AppKit equivalent
            // of IMKTextInput's stringFromRange:actualRange:. Keep its real receipt.
            returnedRange = RecordingNoRange();
            substring = [_textView attributedSubstringForProposedRange:range actualRange:&returnedRange];
        } else {
            substring = [[NSAttributedString alloc] initWithString:[text substringWithRange:range]];
        }
    }
    if (substring == nil) {
        return nil;
    }
    if (_partialDocumentReads && substring.length > 0) {
        substring = [substring attributedSubstringFromRange:NSMakeRange(0, substring.length - 1)];
        if (returnedRange.location != NSNotFound && returnedRange.length > 0) {
            returnedRange.length -= 1;
        }
    }
    if (actualRange != NULL) {
        *actualRange = _wrongActualRange ? RecordingNoRange() : returnedRange;
    }
    return substring;
}

- (NSAttributedString *)attributedSubstringFromRange:(NSRange)range {
    return [self readSubstringFromRange:range actualRange:NULL];
}

- (NSInteger)length {
    [self invokeReadCallback];
    [self requireTextViewMainThread];
    _lengthReadCount += 1;
    return _coordinatesUnavailable || !_documentAccessSupported ? NSNotFound :
        (NSInteger)(_readbackText != nil ? _readbackText.length : self.documentText.length);
}

- (NSString *)stringFromRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    _stringFromRangeReadCount += 1;
    return [self readSubstringFromRange:range actualRange:actualRange].string;
}

- (void)setMarkedText:(id)value selectionRange:(NSRange)selectionRange replacementRange:(NSRange)replacementRange {
    [self requireTextViewMainThread];
    _setMarkedTextCallCount += 1;
    if (_ignoreRangedMarkedText && replacementRange.location != NSNotFound) {
        return;
    }
    NSString *text = PlainText(value);
    NSRange mark = self.nativeMarkedRange;
    NSRange target = replacementRange.location != NSNotFound ? replacementRange :
        (mark.location != NSNotFound ? mark : self.nativeSelection);
    ValidateRange(target, self.documentText.length);
    ValidateRange(selectionRange, text.length);
    if (_misplaceRangedMarkedText && replacementRange.location != NSNotFound) {
        target.location += 1;
        ValidateRange(target, self.documentText.length);
        replacementRange = target;
    }
    if (_plainMarkedTextSelectsWholeString && [value isKindOfClass:[NSString class]]) {
        selectionRange = NSMakeRange(0, text.length);
    }
    if (_textView != nil) {
        [_textView setMarkedText:value selectedRange:selectionRange replacementRange:replacementRange];
    } else {
        [_text replaceCharactersInRange:target withString:text];
        _nativeMarkedRange = text.length == 0 ? RecordingNoRange() : NSMakeRange(target.location, text.length);
        _nativeSelection = NSMakeRange(target.location + selectionRange.location, selectionRange.length);
    }
    if (_wrongMarkedTextSelection) {
        [self setSelection:self.nativeMarkedRange];
    }
    if (_markedTextCallback != nil && !_insideMarkedTextCallback) {
        _insideMarkedTextCallback = YES;
        @try {
            _markedTextCallback();
        } @finally {
            _insideMarkedTextCallback = NO;
        }
    }
}

- (void)insertText:(id)value replacementRange:(NSRange)replacementRange {
    [self requireTextViewMainThread];
    _insertTextCallCount += 1;
    if (_ignoreRangedInsertText && replacementRange.location != NSNotFound) {
        return;
    }
    NSString *text = PlainText(value);
    NSRange mark = self.nativeMarkedRange;
    NSRange target = replacementRange.location != NSNotFound ? replacementRange :
        (mark.location != NSNotFound ? mark : self.nativeSelection);
    ValidateRange(target, self.documentText.length);
    if (_textView != nil) {
        [_textView insertText:value replacementRange:replacementRange];
    } else {
        [_text replaceCharactersInRange:target withString:text];
        _nativeMarkedRange = RecordingNoRange();
        _nativeSelection = NSMakeRange(target.location + text.length, 0);
    }
    if (_insertTextCallback != nil && !_insideInsertCallback) {
        _insideInsertCallback = YES;
        @try {
            _insertTextCallback();
        } @finally {
            _insideInsertCallback = NO;
        }
    }
}

- (void)typeText:(NSString *)text {
    [self requireTextViewMainThread];
    if (_textView != nil) {
        // Host typing is a real text-view insertion, not an IMK mutation attempt.
        // Do not increment IMK counters or trigger fixture IMK callbacks.
        [_textView insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
        return;
    }
    NSRange target = _nativeMarkedRange.location != NSNotFound ? _nativeMarkedRange : _nativeSelection;
    ValidateRange(target, _text.length);
    [_text replaceCharactersInRange:target withString:text];
    _nativeMarkedRange = RecordingNoRange();
    _nativeSelection = NSMakeRange(target.location + text.length, 0);
}

@end
