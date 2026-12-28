//! Platform-neutral input bridge: keys and optional text before the caret in, edit commands out.
//!
//! The commands are one string: `1` if the key was consumed (else `0`), then each command
//! preceded by `\u{1}`: `M<text>` set the composing text, `I<text>` commit it (replacing the
//! composing text), `B<n>` delete n UTF-16 units before the caret.

use super::testing::FakeTextField;
use super::{
    InputMode, InputSession, Key, NoopClient, Range, RecentReply, RecentRequest, TextClient,
    RECENT_WIRE_LIMIT,
};

const SEP: char = '\u{1}';

/// Key kinds shared by JNI and the C interface.
pub const LETTER: i32 = 0;
pub const PRINTABLE: i32 = 1;
pub const DELETE: i32 = 2;
pub const ESCAPE: i32 = 3;
pub const CYCLE: i32 = 4;
pub const ENTER: i32 = 5;
pub const TAB: i32 = 6;

/// Modes, as `Ime::mode` reports them.
pub const MODE_AUTO: i32 = 0;
pub const MODE_KOREAN: i32 = 1;
pub const MODE_ENGLISH: i32 = 2;

fn key_for(kind: i32, ch: char) -> Key {
    match kind {
        LETTER => Key::Letter(ch),
        PRINTABLE => Key::Printable(ch),
        DELETE => Key::Delete,
        ESCAPE => Key::Escape,
        CYCLE => Key::Cycle,
        ENTER => Key::Enter,
        TAB => Key::Tab,
        _ => Key::Other,
    }
}

/// A mirror of the text before the caret that writes down what the session does to it.
struct Recorder {
    field: FakeTextField,
    coordinate_origin: Option<usize>,
    ops: Vec<String>,
}

impl Recorder {
    /// `before`: the editor's text before the caret, `composing` (a suffix of it) underlined.
    fn new(before: &str, composing: &str, coordinate_origin: Option<usize>) -> Self {
        let units: Vec<u16> = before.encode_utf16().collect();
        let plain = units
            .len()
            .checked_sub(composing.encode_utf16().count())
            .expect("the composition is a suffix of the mirrored text");
        let mut field = FakeTextField::new();
        field.insert_text(&String::from_utf16_lossy(&units[..plain]), None);
        if !composing.is_empty() {
            field.set_marked_text(composing);
        }
        Self {
            field,
            coordinate_origin,
            ops: Vec::new(),
        }
    }

    fn to_external(&self, range: Range) -> Range {
        if range.location == super::NOT_FOUND {
            return range;
        }
        let Some(location) = self
            .coordinate_origin
            .and_then(|origin| origin.checked_add(range.location))
        else {
            return Range {
                location: super::NOT_FOUND,
                length: 0,
            };
        };
        if location == super::NOT_FOUND || location.checked_add(range.length).is_none() {
            return Range {
                location: super::NOT_FOUND,
                length: 0,
            };
        }
        Range {
            location,
            length: range.length,
        }
    }

    fn to_local(&self, range: Range) -> Option<Range> {
        if range.location == super::NOT_FOUND {
            return None;
        }
        let origin = self.coordinate_origin?;
        range.location.checked_add(range.length)?;
        let location = range.location.checked_sub(origin)?;
        location.checked_add(range.length)?;
        let local = Range {
            location,
            length: range.length,
        };
        self.field.text_in(local)?;
        Some(local)
    }

    fn composing(&self) -> String {
        let marked = self.field.marked_range();
        self.field.text_in(marked).unwrap_or_default()
    }

    fn render(&self, consumed: bool) -> String {
        let mut out = String::from(if consumed { '1' } else { '0' });
        for op in &self.ops {
            out.push(SEP);
            out.push_str(op);
        }
        out
    }
}

impl TextClient for Recorder {
    fn set_marked_text(&mut self, text: &str) {
        self.field.set_marked_text(text);
        self.ops.push(format!("M{text}"));
    }

    fn insert_text(&mut self, text: &str, replacing: Option<Range>) {
        let mut text = text.to_string();
        let replacing = match replacing {
            Some(range) => {
                let Some(local) = self.to_local(range) else {
                    return;
                };
                let cursor = self.field.selected_range().location;
                let Some(end) = local.location.checked_add(local.length) else {
                    return;
                };
                let Some(deleted) = cursor.checked_sub(local.location) else {
                    return;
                };
                if end > cursor {
                    return;
                }
                // Android deletes relative to the caret; what lies between the range and the
                // caret is typed again after the new text.
                let tail = Range {
                    location: end,
                    length: cursor - end,
                };
                let Some(tail_text) = self.field.text_in(tail) else {
                    return;
                };
                text.push_str(&tail_text);
                self.ops.push(format!("B{deleted}"));
                Some(local)
            }
            None => None,
        };
        self.field.insert_text(&text, replacing);
        self.ops.push(format!("I{text}"));
    }

    fn selected_range(&self) -> Range {
        self.to_external(self.field.selected_range())
    }
    fn marked_range(&self) -> Range {
        self.to_external(self.field.marked_range())
    }
    fn text_in(&self, range: Range) -> Option<String> {
        self.field.text_in(self.to_local(range)?)
    }
}

pub struct Ime {
    session: InputSession,
    composing: String,
    composing_origin: Option<usize>,
}

impl Ime {
    /// An input method over a session the caller built (the desktop text services).
    pub fn with_session(session: InputSession) -> Self {
        Self {
            session,
            composing: String::new(),
            composing_origin: None,
        }
    }

    /// Replaces a reloaded engine without reusing any receipt/occurrence IDs on this handle.
    /// Call reset before loading the replacement to persist ordinary learning first.
    /// No ownership or provenance transfers into the fresh session.
    pub fn replace_session(&mut self, mut session: InputSession) {
        self.discard();
        session.recent.inherit_sequence(&self.session.recent);
        self.session = session;
    }

    /// A new text field: `package` picks the app's policy.
    pub fn activate(&mut self, package: &str) {
        self.reset();
        self.session.activate(Some(package));
    }

    fn run(
        &mut self,
        before: Option<&str>,
        before_start: Option<usize>,
        f: impl FnOnce(&mut InputSession, &mut Recorder) -> bool,
    ) -> String {
        // Do not even reconcile ordinary context while a historical proposal/mark is owned.
        if self.session.recent_busy() {
            return "1".into();
        }
        let had_composition = !self.composing.is_empty();
        let mut origin = match before {
            Some(before) => {
                if had_composition && !before.ends_with(&self.composing) {
                    // Only an owned composition mismatch implies uncertain continuity.
                    self.reset();
                }
                before_start
            }
            None if had_composition => before_start.or(self.composing_origin),
            None => before_start,
        };
        let owned_before;
        let before = match before {
            Some(before) => before,
            None => {
                owned_before = self.composing.clone();
                &owned_before
            }
        };
        if !self.composing.is_empty() {
            let candidate = origin.and_then(|start| {
                before
                    .encode_utf16()
                    .count()
                    .checked_sub(self.composing.encode_utf16().count())
                    .and_then(|offset| start.checked_add(offset))
            });
            if self.composing_origin.is_some()
                && candidate.is_some()
                && candidate != self.composing_origin
            {
                self.reset();
            } else if self.composing_origin.is_none() {
                // A matching suffix never repairs an originally unknown coordinate identity.
                origin = None;
            }
        }
        if origin
            .and_then(|start| start.checked_add(before.encode_utf16().count()))
            .is_none_or(|end| end == super::NOT_FOUND)
        {
            origin = None;
        }
        if origin.is_none() {
            self.session.recent_request(RecentRequest::Invalidate);
        }
        let mut rec = Recorder::new(before, &self.composing, origin);
        let consumed = f(&mut self.session, &mut rec);
        // Without a coordinate identity, any commit made during this call must not leave an
        // undo window that could later be matched to an unrelated recovered document suffix.
        let valid_commit_range = self.session.last_commit.as_ref().is_none_or(|commit| {
            commit.location != super::NOT_FOUND
                && commit
                    .location
                    .checked_add(commit.text.encode_utf16().count())
                    .is_some_and(|end| end != super::NOT_FOUND)
        });
        if origin.is_none() || !valid_commit_range {
            self.session.close_flip_window();
        }
        self.composing = rec.composing();
        let marked = rec.marked_range();
        self.composing_origin = (!self.composing.is_empty() && marked.location != super::NOT_FOUND)
            .then_some(marked.location);
        rec.render(consumed)
    }

    /// `before_start` is the UTF-16 coordinate of `before`'s first unit in the caller's stable
    /// text-field coordinate domain. With no `before`, it is the owned composition's start;
    /// `None` with no saved composing origin means the coordinate identity is unknown.
    /// A null context retains a known owned origin. A later matching suffix does not restore
    /// the identity of a commit made while its origin was unknown. `Some(before)` is authoritative,
    /// including `Some("")`. When before is `None`, only this bridge's composition is retained,
    /// not external text or committed history.
    pub fn key(
        &mut self,
        kind: i32,
        ch: char,
        before: Option<&str>,
        before_start: Option<usize>,
    ) -> String {
        self.run(before, before_start, |s, c| s.handle(key_for(kind, ch), c))
    }

    /// Forgets the word in progress; the app already ended its composition or changed text-field
    /// coordinate domains (focus, document, or caret moved). Transiently unavailable text may use
    /// `None` without resetting while the same owned composition remains active.
    pub fn reset(&mut self) {
        self.session.commit_for_new_context(&mut NoopClient);
        self.composing.clear();
        self.composing_origin = None;
    }

    /// Strict, bounded historical protocol. An edit is only a proposal; the caller must
    /// apply it outside this call and acknowledge exact observed document state.
    pub fn reconversion(&mut self, request: &str) -> String {
        let request = (request.len() <= RECENT_WIRE_LIMIT)
            .then(|| serde_json::from_str::<RecentRequest>(request).ok())
            .flatten();
        let response = match request {
            Some(request) => self.session.recent_request(request),
            None => {
                self.session.recent_request(RecentRequest::Invalidate);
                RecentReply::Error {
                    reason: "invalid_request".into(),
                }
            }
        };
        match serde_json::to_string(&response) {
            Ok(response) if response.len() <= RECENT_WIRE_LIMIT => response,
            _ => {
                self.session.recent_request(RecentRequest::Invalidate);
                r#"{"status":"error","reason":"invalid_reply"}"#.into()
            }
        }
    }

    /// Same-field termination uses only owned composing text and its saved absolute origin.
    /// It retains recent ownership; an active historical edit must be terminated separately.
    pub fn end_composition(&mut self) -> String {
        if self.session.recent_busy() {
            return "1".into();
        }
        // An idle commitComposition callback has no coordinate observation and must not
        // invalidate entries already captured in this same field.
        let mut rec = Recorder::new(&self.composing, &self.composing, self.composing_origin);
        let consumed = self.session.end_composition(&mut rec);
        self.composing = rec.composing();
        if self.composing.is_empty() {
            self.composing_origin = None;
        }
        rec.render(consumed)
    }

    /// Secure/anomalous teardown: no client calls, finalization, learning or History access.
    pub fn discard(&mut self) {
        self.composing.clear();
        self.composing_origin = None;
        self.session.discard();
    }

    /// Pauses or resumes tacit using the same text and coordinate contract as `key`.
    pub fn toggle_pause(&mut self, before: Option<&str>, before_start: Option<usize>) -> String {
        self.run(before, before_start, |s, c| {
            s.toggle_pause(c);
            true
        })
    }

    pub fn paused(&self) -> bool {
        self.session.paused()
    }

    /// The current owned mark, for adapters whose editor can clip the mark itself.
    pub fn composing_text(&self) -> &str {
        &self.composing
    }

    pub fn is_converting(&self) -> bool {
        self.session.is_converting()
    }

    /// Next mode (tacit → Korean → English), under the same contract as `toggle_pause`.
    pub fn cycle_mode(&mut self, before: Option<&str>, before_start: Option<usize>) -> String {
        self.run(before, before_start, |s, c| {
            s.cycle_mode(c);
            true
        })
    }

    /// `MODE_AUTO`, `MODE_KOREAN` or `MODE_ENGLISH`.
    pub fn mode(&self) -> i32 {
        match self.session.mode() {
            InputMode::Auto => MODE_AUTO,
            InputMode::Korean => MODE_KOREAN,
            InputMode::English => MODE_ENGLISH,
        }
    }

    /// The readings of the word being typed, each preceded by `\u{1}` and `1` when it is the one
    /// shown (else `0`); empty when there is nothing to choose.
    pub fn readings(&self) -> String {
        let mut out = String::new();
        for reading in self.session.readings() {
            out.push(SEP);
            out.push(if reading.shown { '1' } else { '0' });
            out.push_str(&reading.text);
        }
        out
    }

    /// Reads the word as the `index`th of `readings`; the reply is as for `key`.
    pub fn choose_reading(
        &mut self,
        index: usize,
        before: Option<&str>,
        before_start: Option<usize>,
    ) -> String {
        self.run(before, before_start, |s, c| s.choose_reading(index, c))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ime() -> Ime {
        let languages = crate::Languages::legacy(false);
        let session = InputSession::new(
            crate::make_engine(None, &languages),
            crate::AppPolicies::default(),
            true,
        );
        let mut ime = Ime::with_session(session);
        ime.activate("test");
        assert!(ime
            .reconversion(r#"{"type":"enable","enabled":true}"#)
            .contains("accepted"));
        ime
    }

    #[test]
    fn saved_composition_origin_survives_null_context_and_same_field_end() {
        let mut ime = ime();
        ime.key(LETTER, 'd', Some("prefix "), Some(0));
        for ch in "kssud".chars() {
            ime.key(LETTER, ch, None, None);
        }
        assert_eq!(ime.composing_origin, Some(7));
        assert_eq!(ime.end_composition(), "1\u{1}I안녕");
        assert!(ime.composing.is_empty());
        assert_eq!(ime.composing_origin, None);
        let capture = ime.reconversion(r#"{"type":"capture"}"#);
        assert!(capture.contains("\"location\":7"), "{capture}");
        assert!(capture.contains("\"text\":\"안녕\""), "{capture}");
        assert_eq!(ime.end_composition(), "1");
        assert_eq!(ime.reconversion(r#"{"type":"capture"}"#), capture);
    }

    #[test]
    fn unknown_origin_cannot_be_recovered_by_a_matching_owned_suffix() {
        let mut ime = ime();
        ime.key(LETTER, 'd', None, None);
        let before = ime.composing.clone();
        ime.key(LETTER, 'k', Some(&before), Some(20));
        assert_eq!(ime.composing_origin, None);
        ime.end_composition();
        assert_eq!(
            ime.reconversion(r#"{"type":"capture"}"#),
            r#"{"status":"none"}"#
        );
        assert!(!ime.session.has_flip_window());
    }

    #[test]
    fn owned_mismatch_resets_but_idle_navigation_preserves_capture() {
        let mut ime = ime();
        ime.key(LETTER, 'd', Some(""), Some(0));
        let mut fresh = self::ime();
        assert_eq!(
            ime.key(LETTER, 'k', Some(""), Some(0)),
            fresh.key(LETTER, 'k', Some(""), Some(0))
        );
        ime.discard();
        for ch in "dkssud".chars() {
            ime.key(LETTER, ch, None, Some(0));
        }
        ime.end_composition();
        let capture = ime.reconversion(r#"{"type":"capture"}"#);
        assert!(capture.contains("\"status\":\"capture\""));
        ime.key(99, '\0', Some("different caret"), Some(0));
        assert_eq!(ime.reconversion(r#"{"type":"capture"}"#), capture);
    }

    #[test]
    fn changed_absolute_composition_origin_is_not_repaired_by_equal_text() {
        let mut ime = ime();
        ime.key(LETTER, 'd', Some("prefix "), Some(0));
        let before = format!("other {}", ime.composing);
        let mut fresh = self::ime();
        assert_eq!(
            ime.key(LETTER, 'k', Some(&before), Some(100)),
            fresh.key(LETTER, 'k', Some(&before), Some(100))
        );
        assert_eq!(ime.composing_origin, fresh.composing_origin);
    }

    #[test]
    fn pending_and_open_history_block_every_ordinary_mutator_before_context_reconciliation() {
        use super::super::{CaptureObservation, CaptureStage, RecentAction, RecentRange, Snapshot};
        let mut ime = ime();
        for ch in "dkssud".chars() {
            ime.key(LETTER, ch, None, Some(0));
        }
        ime.end_composition();
        let RecentReply::Capture { id, .. } =
            serde_json::from_str::<RecentReply>(&ime.reconversion(r#"{"type":"capture"}"#))
                .unwrap()
        else {
            panic!("capture")
        };
        let request = RecentRequest::CaptureAck {
            id,
            stage: CaptureStage::Word,
            observation: Some(CaptureObservation {
                range: RecentRange {
                    location: 0,
                    length: 2,
                },
                text: "안녕".into(),
                selected: RecentRange {
                    location: 2,
                    length: 0,
                },
                marked: None,
            }),
        };
        assert!(ime
            .reconversion(&serde_json::to_string(&request).unwrap())
            .contains("accepted"));
        let snapshot = Snapshot {
            document_length: 2,
            start: 0,
            text: "안녕".into(),
            selected: RecentRange {
                location: 1,
                length: 0,
            },
            marked: None,
        };
        let request = RecentRequest::Prepare {
            action: RecentAction::Cycle,
            snapshot,
        };
        let RecentReply::Edit {
            id,
            range,
            text,
            caret,
            ..
        } = serde_json::from_str::<RecentReply>(
            &ime.reconversion(&serde_json::to_string(&request).unwrap()),
        )
        .unwrap()
        else {
            panic!("edit")
        };
        for acknowledged in [false, true] {
            if acknowledged {
                let length = text.encode_utf16().count() as i64;
                let request = RecentRequest::Ack {
                    id: id.clone(),
                    snapshot: Some(Snapshot {
                        document_length: length,
                        start: 0,
                        text: text.clone(),
                        selected: RecentRange {
                            location: caret,
                            length: 0,
                        },
                        marked: Some(RecentRange {
                            location: range.location,
                            length,
                        }),
                    }),
                };
                assert!(ime
                    .reconversion(&serde_json::to_string(&request).unwrap())
                    .contains("accepted"));
            }
            assert_eq!(ime.key(LETTER, 'x', Some("mismatch"), None), "1");
            assert_eq!(ime.toggle_pause(None, None), "1");
            assert_eq!(ime.cycle_mode(None, None), "1");
            assert_eq!(ime.choose_reading(0, None, None), "1");
            assert_eq!(ime.end_composition(), "1");
            assert!(!ime.paused());
            assert_eq!(ime.mode(), MODE_AUTO);
            assert!(ime.composing.is_empty());
            assert!(ime.session.recent_busy());
        }
        ime.discard();
        assert!(!ime.session.recent_busy());
    }

    #[test]
    fn malformed_wire_and_discard_clear_transient_ownership() {
        for request in [
            "{",
            r#"{"type":"capture","extra":true}"#,
            r#"{"type":"unknown"}"#,
        ] {
            let mut ime = ime();
            ime.key(LETTER, 'd', Some(""), Some(0));
            ime.end_composition();
            assert!(ime.reconversion(request).contains("\"status\":\"error\""));
            assert_eq!(
                ime.reconversion(r#"{"type":"capture"}"#),
                r#"{"status":"none"}"#
            );
        }
        let mut ime = ime();
        ime.key(LETTER, 'd', Some(""), Some(0));
        ime.discard();
        assert!(ime.composing.is_empty());
        assert_eq!(ime.composing_origin, None);
        assert_eq!(ime.end_composition(), "1");
        assert_eq!(
            ime.reconversion(r#"{"type":"capture"}"#),
            r#"{"status":"none"}"#
        );
        assert!(ime
            .reconversion(&" ".repeat(super::super::RECENT_WIRE_LIMIT + 1))
            .contains("error"));
    }

    #[test]
    fn unrepresentable_commit_coordinates_cannot_leave_a_flip_window() {
        for origin in [
            super::super::NOT_FOUND,
            super::super::NOT_FOUND - 1,
            super::super::NOT_FOUND - 2,
        ] {
            let languages = crate::Languages::legacy(false);
            let session = InputSession::new(
                crate::make_engine(None, &languages),
                crate::AppPolicies::default(),
                true,
            );
            let mut ime = Ime::with_session(session);
            ime.activate("test");
            assert!(ime.key(LETTER, 'd', None, Some(origin)).starts_with('1'));
            ime.key(PRINTABLE, '💡', None, Some(origin));
            assert!(!ime.session.has_flip_window());
        }
    }
}
