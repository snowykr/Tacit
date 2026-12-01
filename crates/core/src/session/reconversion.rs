//! Bounded, transient ownership of whole committed words. Native edits are proposals until
//! an exact receipt arrives; ordinary TextClient output is never an acknowledgement.

use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

use super::{utf16_len, InputSession, Range, TextClient, NOT_FOUND};
use crate::decide::engine::{DecisionEngine, Language};

pub const RECENT_WIRE_LIMIT: usize = 64 * 1024;
const MAX_ENTRIES: usize = 20;
const MAX_KEYS: usize = 256;
const MAX_WORD: usize = 1024;
const MAX_PAYLOAD: usize = 16 * 1024;
const MAX_SNAPSHOT: usize = 4098;

/// Document-relative UTF-16 coordinates. Unlike ordinary Range, wire ranges are signed and
/// every operation checks both bounds and addition before converting to platform offsets.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecentRange {
    pub location: i64,
    pub length: i64,
}

impl RecentRange {
    fn end(self) -> Option<i64> {
        (self.location >= 0 && self.length >= 0)
            .then(|| self.location.checked_add(self.length))
            .flatten()
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Snapshot {
    pub document_length: i64,
    pub start: i64,
    pub text: String,
    pub selected: RecentRange,
    pub marked: Option<RecentRange>,
}

impl Snapshot {
    fn end(&self) -> Option<i64> {
        self.start
            .checked_add(i64::try_from(utf16_len(&self.text)).ok()?)
    }

    fn valid(&self) -> bool {
        if self.start < 0 || self.document_length < 0 || utf16_len(&self.text) > MAX_SNAPSHOT {
            return false;
        }
        let Some(end) = self.end() else { return false };
        if end > self.document_length || !self.contains(self.selected) {
            return false;
        }
        self.marked.is_none_or(|r| r.length > 0 && self.contains(r))
    }

    fn contains(&self, r: RecentRange) -> bool {
        r.end().is_some_and(|end| end <= self.document_length) && self.slice(r).is_some()
    }

    fn slice(&self, r: RecentRange) -> Option<&str> {
        let start = r.location.checked_sub(self.start)?;
        let end = r.end()?.checked_sub(self.start)?;
        let a = byte_at(&self.text, usize::try_from(start).ok()?)?;
        let b = byte_at(&self.text, usize::try_from(end).ok()?)?;
        self.text.get(a..b)
    }
}

/// An actualRange readback, not the requested range. No document-length query is needed
/// on the ordinary capture path. `None` in CaptureAck reports failed/unavailable access.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CaptureObservation {
    pub range: RecentRange,
    pub text: String,
    pub selected: RecentRange,
    pub marked: Option<RecentRange>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CaptureStage {
    Word,
    Boundary,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecentAction {
    Open,
    Cycle,
    Confirm,
    Cancel,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecentEditAction {
    Mark,
    Insert,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum RecentRequest {
    Enable {
        enabled: bool,
    },
    Capture,
    CaptureAck {
        id: String,
        stage: CaptureStage,
        observation: Option<CaptureObservation>,
    },
    /// Settled word+host-delimiter receipt, optionally following one witnessed Left.
    CaptureCommitted {
        id: String,
        /// Adapter observed exactly one plain Left after host Space, with no edits.
        moved_left: bool,
        observation: CaptureObservation,
    },
    LocalRead {
        selected: RecentRange,
    },
    LocalPrepare {
        observation: CaptureObservation,
    },
    LocalAck {
        id: String,
        observation: Option<CaptureObservation>,
    },
    Prepare {
        action: RecentAction,
        snapshot: Snapshot,
    },
    Ack {
        id: String,
        snapshot: Option<Snapshot>,
    },
    DeletePrepare {
        snapshot: Snapshot,
    },
    DeleteAck {
        id: String,
        snapshot: Option<Snapshot>,
    },
    Invalidate,
}

impl<'de> Deserialize<'de> for RecentRequest {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        // Serde's internally tagged unit variants ignore extra fields even with
        // deny_unknown_fields. Empty struct variants enforce the same closed object shape
        // as the other requests, without changing the public Rust variants or wire names.
        #[derive(Deserialize)]
        #[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
        enum Wire {
            Enable {
                enabled: bool,
            },
            Capture {},
            CaptureAck {
                id: String,
                stage: CaptureStage,
                observation: Option<CaptureObservation>,
            },
            CaptureCommitted {
                id: String,
                moved_left: bool,
                observation: CaptureObservation,
            },
            LocalRead {
                selected: RecentRange,
            },
            LocalPrepare {
                observation: CaptureObservation,
            },
            LocalAck {
                id: String,
                observation: Option<CaptureObservation>,
            },
            Prepare {
                action: RecentAction,
                snapshot: Snapshot,
            },
            Ack {
                id: String,
                snapshot: Option<Snapshot>,
            },
            DeletePrepare {
                snapshot: Snapshot,
            },
            DeleteAck {
                id: String,
                snapshot: Option<Snapshot>,
            },
            Invalidate {},
        }

        Ok(match Wire::deserialize(deserializer)? {
            Wire::Enable { enabled } => Self::Enable { enabled },
            Wire::Capture {} => Self::Capture,
            Wire::CaptureAck {
                id,
                stage,
                observation,
            } => Self::CaptureAck {
                id,
                stage,
                observation,
            },
            Wire::CaptureCommitted {
                id,
                moved_left,
                observation,
            } => Self::CaptureCommitted {
                id,
                moved_left,
                observation,
            },
            Wire::LocalRead { selected } => Self::LocalRead { selected },
            Wire::LocalPrepare { observation } => Self::LocalPrepare { observation },
            Wire::LocalAck { id, observation } => Self::LocalAck { id, observation },
            Wire::Prepare { action, snapshot } => Self::Prepare { action, snapshot },
            Wire::Ack { id, snapshot } => Self::Ack { id, snapshot },
            Wire::DeletePrepare { snapshot } => Self::DeletePrepare { snapshot },
            Wire::DeleteAck { id, snapshot } => Self::DeleteAck { id, snapshot },
            Wire::Invalidate {} => Self::Invalidate,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case", deny_unknown_fields)]
pub enum RecentReply {
    Disabled,
    None,
    Capture {
        /// Receipt ID, distinct from the stable occurrence ID. A flip gets a fresh receipt.
        id: String,
        occurrence: String,
        range: RecentRange,
        text: String,
        boundary: String,
        stage: CaptureStage,
    },
    Edit {
        id: String,
        action: RecentEditAction,
        range: RecentRange,
        text: String,
        caret: i64,
    },
    LocalTarget {
        range: RecentRange,
    },
    DeleteReady {
        id: String,
    },
    Accepted,
    Rejected {
        reason: String,
    },
    Error {
        reason: String,
    },
}

fn rejected(reason: &str) -> RecentReply {
    RecentReply::Rejected {
        reason: reason.into(),
    }
}

fn byte_at(text: &str, offset: usize) -> Option<usize> {
    let mut units = 0;
    for (byte, ch) in text.char_indices() {
        if units == offset {
            return Some(byte);
        }
        units += ch.len_utf16();
        if units > offset {
            return None;
        }
    }
    (units == offset).then_some(text.len())
}

fn boundary(ch: char) -> bool {
    // Conservative complete-token separators. Other Unicode symbols, letters and combining
    // sequences are not guessed to be boundaries without a Unicode word-break dependency.
    ch.is_whitespace() || (ch.is_ascii_punctuation() && ch != '_')
}

fn valid_word(text: &str) -> bool {
    !text.is_empty() && utf16_len(text) <= MAX_WORD && text.chars().all(|ch| ch.is_alphabetic())
}

fn parse_id(id: &str) -> Option<u64> {
    if id.is_empty()
        || id.len() > 20
        || id.starts_with('0')
        || !id.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    id.parse::<u64>().ok().filter(|n| *n != 0)
}

struct Origin {
    location: i64,
    left: String,
}

struct Entry {
    id: u64,
    keys: String,
    text: String,
    range: RecentRange,
    left: String,
    boundary: String,
    baseline: Language,
    language: Language,
    ready: bool,
    /// One committed local correction is one learning example, not each toggle.
    local_recorded: bool,
}

impl Entry {
    fn payload(&self) -> usize {
        self.keys.len() + self.text.len() + self.left.len() + self.boundary.len()
    }
}

struct Capture {
    id: u64,
    occurrence: u64,
    text: String,
    language: Language,
    stage: CaptureStage,
    /// A flip has already inserted the delimiter, unlike a host's pending printable key.
    flipped: bool,
}

struct Open {
    occurrence: u64,
    original: String,
    original_language: Language,
    text: String,
    language: Language,
}

struct Pending {
    id: u64,
    action: RecentAction,
    range: RecentRange,
    text: String,
    language: Language,
    before: Snapshot,
}

struct PendingLocal {
    id: u64,
    occurrence: u64,
    range: RecentRange,
    text: String,
    language: Language,
    before: CaptureObservation,
}

struct PendingDelete {
    id: u64,
    occurrence: u64,
    before: Snapshot,
}

pub(super) struct Recent {
    enabled: bool,
    next_id: Option<u64>,
    entries: VecDeque<Entry>,
    origin: Option<Origin>,
    capture: Option<Capture>,
    open: Option<Open>,
    pending: Option<Pending>,
    local: Option<PendingLocal>,
    delete: Option<PendingDelete>,
}

impl Default for Recent {
    fn default() -> Self {
        Self {
            enabled: false,
            next_id: Some(1),
            entries: VecDeque::new(),
            origin: None,
            capture: None,
            open: None,
            pending: None,
            local: None,
            delete: None,
        }
    }
}

impl Recent {
    /// Engine replacement retains only the handle-lifetime ID sequence, including exhaustion.
    pub(super) fn inherit_sequence(&mut self, previous: &Self) {
        self.next_id = previous.next_id;
    }

    pub(super) fn clear(&mut self) {
        // IDs are never reset, including disable/re-enable and secure discard.
        self.entries.clear();
        self.origin = None;
        self.capture = None;
        self.open = None;
        self.pending = None;
        self.local = None;
        self.delete = None;
    }

    pub(super) fn clear_origin(&mut self) {
        self.origin = None;
    }

    fn id(&mut self) -> Option<u64> {
        let id = self.next_id?;
        self.next_id = id.checked_add(1);
        Some(id)
    }

    fn payload(&self) -> usize {
        self.entries.iter().map(Entry::payload).sum::<usize>()
            + self.origin.as_ref().map_or(0, |o| o.left.len())
            + self.capture.as_ref().map_or(0, |c| c.text.len())
            + self
                .open
                .as_ref()
                .map_or(0, |o| o.original.len() + o.text.len())
            + self.pending.as_ref().map_or(0, |p| p.text.len())
            + self.local.as_ref().map_or(0, |p| p.text.len())
    }

    fn room(&mut self, extra: usize, protect: Option<u64>, adding: bool) -> bool {
        while self
            .payload()
            .checked_add(extra)
            .is_none_or(|n| n > MAX_PAYLOAD)
            || (adding && self.entries.len() >= MAX_ENTRIES)
        {
            let Some(index) = self.entries.iter().position(|e| Some(e.id) != protect) else {
                return false;
            };
            let removed = self.entries.remove(index).unwrap();
            if self
                .capture
                .as_ref()
                .is_some_and(|c| c.occurrence == removed.id)
            {
                self.capture = None;
            }
        }
        true
    }

    fn entry(&self, id: u64) -> Option<&Entry> {
        self.entries.iter().find(|e| e.id == id)
    }

    fn fail_capture(&mut self) {
        if let Some(c) = self.capture.take() {
            self.entries.retain(|e| e.id != c.occurrence);
        }
    }
}

impl InputSession {
    /// The sole historical request boundary. Callers enable it only with authoritative
    /// document coordinates, and apply Edit replies synchronously before sending Ack.
    pub fn recent_request(&mut self, request: RecentRequest) -> RecentReply {
        if self.recent.delete.is_some() && !matches!(&request, RecentRequest::DeleteAck { .. }) {
            self.recent.clear();
        }
        match request {
            RecentRequest::Enable { enabled } => {
                self.recent.clear();
                self.recent.enabled = enabled;
                if enabled {
                    RecentReply::Accepted
                } else {
                    RecentReply::Disabled
                }
            }
            RecentRequest::Invalidate => {
                self.recent.clear();
                RecentReply::Accepted
            }
            _ if !self.recent.enabled => RecentReply::Disabled,
            RecentRequest::Capture => self.recent_capture(),
            RecentRequest::CaptureAck {
                id,
                stage,
                observation,
            } => self.recent_capture_ack(&id, stage, observation),
            RecentRequest::CaptureCommitted {
                id,
                moved_left,
                observation,
            } => self.recent_capture_committed(&id, moved_left, observation),
            RecentRequest::LocalRead { selected } => self.recent_local_read(selected),
            RecentRequest::LocalPrepare { observation } => self.recent_local_prepare(observation),
            RecentRequest::LocalAck { id, observation } => self.recent_local_ack(&id, observation),
            RecentRequest::Prepare { action, snapshot } => self.recent_prepare(action, snapshot),
            RecentRequest::Ack { id, snapshot } => self.recent_ack(&id, snapshot),
            RecentRequest::DeletePrepare { snapshot } => self.recent_delete_prepare(snapshot),
            RecentRequest::DeleteAck { id, snapshot } => self.recent_delete_ack(&id, snapshot),
        }
    }

    /// Ordinary keys/mode/pause/commit cannot bypass a proposed or open historical edit.
    pub fn recent_busy(&self) -> bool {
        self.recent.open.is_some()
            || self.recent.pending.is_some()
            || self.recent.local.is_some()
            || self.recent.delete.is_some()
    }

    /// Same-field composition termination. False means historical termination is required
    /// first; no native mutation or ordinary finalization was attempted.
    pub fn end_composition(&mut self, client: &mut dyn TextClient) -> bool {
        if self.recent_busy() {
            return false;
        }
        self.commit(client);
        true
    }

    /// Secure/anomalous teardown: no reads, edits, finalize, learning, or History calls.
    pub fn discard(&mut self) {
        self.recent.clear();
        self.last_commit = None;
        self.word.reset();
        self.last_recorded = None;
        self.previous_language = None;
        self.word_after_digit = false;
        self.word_before_digit = false;
        self.width.after_digit = false;
        self.edited_back = false;
        self.last_trace = None;
        #[cfg(feature = "japanese")]
        {
            self.ja.conversion = None;
            self.ja.live_cache = None;
            self.ja.live_suppressed = false;
            self.ja.added_n_marker = false;
            self.width.open_brackets.clear();
        }
    }

    pub(super) fn recent_start(&mut self, client: &dyn TextClient) {
        if !self.recent.enabled {
            return;
        }
        self.recent.origin = None;
        self.recent.fail_capture();
        let selected = client.selected_range();
        if selected.location == NOT_FOUND
            || selected.length != 0
            || client.marked_range().location != NOT_FOUND
        {
            self.recent.clear();
            return;
        }
        let Ok(location) = i64::try_from(selected.location) else {
            self.recent.clear();
            return;
        };
        // Ordinary insertion never rebases history. Keep only anchors wholly before it.
        self.recent
            .entries
            .retain(|e| e.range.end().is_some_and(|end| end < location));
        let left = if location == 0 {
            String::new()
        } else {
            let Some(left) = client.text_in(Range {
                location: selected.location - 1,
                length: 1,
            }) else {
                return;
            };
            if utf16_len(&left) != 1 || !left.chars().next().is_some_and(boundary) {
                return;
            }
            left
        };
        if self.recent.room(left.len(), None, false) {
            self.recent.origin = Some(Origin { location, left });
        }
    }

    pub(super) fn recent_check_origin(&mut self, client: &dyn TextClient) {
        if !self.recent.enabled {
            return;
        }
        let Some(origin) = &self.recent.origin else {
            return;
        };
        let mark = client.marked_range();
        let caret = client.selected_range();
        if mark.location == NOT_FOUND
            || i64::try_from(mark.location).ok() != Some(origin.location)
            || mark.location.checked_add(mark.length) != Some(caret.location)
            || caret.length != 0
        {
            self.recent.clear();
        }
    }

    /// Called before finish_word takes/resets the original key buffer and visible baseline.
    pub(super) fn recent_stage_word(
        &mut self,
        text: &str,
        language: Language,
        baseline: Language,
        expected: &str,
    ) -> Option<u64> {
        let origin = self.recent.origin.take()?;
        let keys = self.word.keys();
        if !self.recent.enabled
            || keys.is_empty()
            || keys.len() > MAX_KEYS
            || !keys.bytes().all(|b| b.is_ascii_alphabetic())
            || !valid_word(text)
            || language == Language::Japanese
            || (self.word.forced_by_user() && self.word.correction_origin().is_none())
            || (!expected.is_empty() && !expected.chars().all(boundary))
        {
            return None;
        }
        let length = i64::try_from(utf16_len(text)).ok()?;
        let range = RecentRange {
            location: origin.location,
            length,
        };
        range
            .end()?
            .checked_add(i64::try_from(utf16_len(expected)).ok()?)?;
        let extra = keys.len() + text.len() * 2 + origin.left.len() + expected.len();
        self.recent.fail_capture();
        if !self.recent.room(extra, None, true) {
            return None;
        }
        // Own the key string only after both its input and retained-payload bounds pass.
        let keys = keys.to_owned();
        let occurrence = self.recent.id()?;
        let id = self.recent.id()?;
        self.recent.entries.push_back(Entry {
            id: occurrence,
            keys,
            text: text.into(),
            range,
            left: origin.left,
            boundary: expected.into(),
            baseline,
            language,
            ready: false,
            local_recorded: false,
        });
        self.recent.capture = Some(Capture {
            id,
            occurrence,
            text: text.into(),
            language,
            stage: CaptureStage::Word,
            flipped: false,
        });
        Some(occurrence)
    }

    /// An adjacent flip owns the same occurrence, but always needs a fresh native receipt.
    pub(super) fn recent_stage_flip(
        &mut self,
        occurrence: Option<u64>,
        text: &str,
        language: Language,
    ) {
        let Some(occurrence) = occurrence else { return };
        self.recent.fail_capture();
        if self.recent.entry(occurrence).is_none() {
            return;
        }
        if !valid_word(text)
            || language == Language::Japanese
            || !self.recent.room(text.len(), Some(occurrence), false)
        {
            self.recent.entries.retain(|e| e.id != occurrence);
            return;
        }
        let Some(id) = self.recent.id() else {
            self.recent.clear();
            return;
        };
        if let Some(entry) = self.recent.entries.iter_mut().find(|e| e.id == occurrence) {
            entry.ready = false;
        }
        self.recent.capture = Some(Capture {
            id,
            occurrence,
            text: text.into(),
            language,
            stage: CaptureStage::Boundary,
            flipped: true,
        });
    }

    fn recent_capture(&self) -> RecentReply {
        let Some(c) = &self.recent.capture else {
            return RecentReply::None;
        };
        let Some(e) = self.recent.entry(c.occurrence) else {
            return RecentReply::None;
        };
        RecentReply::Capture {
            id: c.id.to_string(),
            occurrence: e.id.to_string(),
            range: RecentRange {
                location: e.range.location,
                length: utf16_len(&c.text) as i64,
            },
            text: c.text.clone(),
            boundary: e.boundary.clone(),
            stage: c.stage,
        }
    }

    fn recent_capture_ack(
        &mut self,
        id: &str,
        stage: CaptureStage,
        observation: Option<CaptureObservation>,
    ) -> RecentReply {
        let Some(c) = &self.recent.capture else {
            return rejected("stale_capture");
        };
        if parse_id(id) != Some(c.id) || c.stage != stage {
            return rejected("stale_capture");
        }
        let Some(e) = self.recent.entry(c.occurrence) else {
            return rejected("stale_capture");
        };
        let expected_length = utf16_len(&c.text)
            + if stage == CaptureStage::Boundary {
                utf16_len(&e.boundary)
            } else {
                0
            };
        let expected_range = RecentRange {
            location: e.range.location,
            length: expected_length as i64,
        };
        let valid = observation.as_ref().is_some_and(|o| {
            o.range == expected_range
                && o.range.end().is_some()
                && utf16_len(&o.text) == expected_length
                && expected_length <= MAX_WORD + 2
                && o.marked.is_none()
                && (if stage == CaptureStage::Boundary && !c.flipped {
                    o.selected.length == 0
                        && o.selected.location >= expected_range.location
                        && o.selected.location <= expected_range.end().unwrap()
                        && usize::try_from(o.selected.location - expected_range.location)
                            .ok()
                            .is_some_and(|offset| byte_at(&o.text, offset).is_some())
                } else {
                    o.selected
                        == (RecentRange {
                            location: expected_range.end().unwrap(),
                            length: 0,
                        })
                })
                && if stage == CaptureStage::Boundary {
                    o.text.strip_prefix(&c.text) == Some(e.boundary.as_str())
                } else {
                    o.text == c.text
                }
        });
        if !valid {
            self.recent.fail_capture();
            return rejected("capture_mismatch");
        }
        if stage == CaptureStage::Word && !e.boundary.is_empty() {
            self.recent.capture.as_mut().unwrap().stage = CaptureStage::Boundary;
            return RecentReply::Accepted;
        }
        let c = self.recent.capture.take().unwrap();
        let old_range = self.recent.entry(c.occurrence).unwrap().range;
        let new_length = utf16_len(&c.text) as i64;
        if c.flipped && !self.recent_translate(c.occurrence, old_range, new_length) {
            self.recent.clear();
            return rejected("range_overflow");
        }
        if let Some(e) = self
            .recent
            .entries
            .iter_mut()
            .find(|e| e.id == c.occurrence)
        {
            e.text = c.text;
            e.language = c.language;
            e.range.length = new_length;
            e.ready = true;
        }
        RecentReply::Accepted
    }

    fn recent_capture_committed(
        &mut self,
        id: &str,
        moved_left: bool,
        observation: CaptureObservation,
    ) -> RecentReply {
        let Some(c) = &self.recent.capture else {
            return rejected("stale_capture");
        };
        if parse_id(id) != Some(c.id) {
            return rejected("stale_capture");
        }
        let Some(e) = self.recent.entry(c.occurrence) else {
            return rejected("stale_capture");
        };
        let expected = format!("{}{}", c.text, e.boundary);
        let range = RecentRange {
            location: e.range.location,
            length: utf16_len(&expected) as i64,
        };
        let Some(end) = range.end() else {
            self.recent.fail_capture();
            return rejected("range_overflow");
        };
        // The only navigation waiver is one observed plain Left after ASCII Space.
        // Never infer an old caret from a short echo or accept an arbitrary in-word caret.
        let caret = if moved_left && e.boundary == " " {
            end - 1
        } else if !moved_left {
            end
        } else {
            self.recent.fail_capture();
            return rejected("capture_selection");
        };
        if e.boundary.is_empty()
            || observation.range != range
            || !local_observation_valid(&observation)
            || observation.text != expected
            || observation.selected
                != (RecentRange {
                    location: caret,
                    length: 0,
                })
        {
            self.recent.fail_capture();
            return rejected("capture_mismatch");
        }
        // Reuse the existing translation/ownership settlement, now with Boundary semantics.
        self.recent.capture.as_mut().unwrap().stage = CaptureStage::Boundary;
        self.recent_capture_ack(id, CaptureStage::Boundary, Some(observation))
    }

    fn local_candidate(&self, selected: RecentRange) -> Option<&Entry> {
        if selected.length != 0 || selected.end().is_none() {
            return None;
        }
        self.recent.entries.iter().rev().find(|e| {
            let Some(end) = e.range.end() else {
                return false;
            };
            e.ready
                && !e.boundary.is_empty()
                && (e.range.location == 0 || !e.left.is_empty())
                && e.range.location < selected.location
                && (selected.location <= end
                    || end.checked_add(utf16_len(&e.boundary) as i64) == Some(selected.location))
        })
    }

    fn recent_local_read(&self, selected: RecentRange) -> RecentReply {
        if selected.length != 0 || selected.end().is_none() {
            return rejected("selection");
        }
        if !self.policy.enabled
            || self.paused
            || self.recent_busy()
            || !self.word.is_empty()
            || self.is_converting()
            || self.recent.capture.is_some()
        {
            return RecentReply::None;
        }
        let Some(e) = self.local_candidate(selected) else {
            return RecentReply::None;
        };
        let Some(range) = local_extent(e) else {
            return rejected("range_overflow");
        };
        RecentReply::LocalTarget { range }
    }

    fn recent_local_prepare(&mut self, observation: CaptureObservation) -> RecentReply {
        if self.recent_busy() {
            return rejected("edit_pending");
        }
        if !self.policy.enabled
            || self.paused
            || !self.word.is_empty()
            || self.is_converting()
            || self.recent.capture.is_some()
        {
            return rejected("inactive");
        }
        let Some(e) = self.local_candidate(observation.selected) else {
            return RecentReply::None;
        };
        if !local_observation_valid(&observation)
            || local_extent(e) != Some(observation.range)
            || observation.text != format!("{}{}{}", e.left, e.text, e.boundary)
        {
            self.recent.clear();
            return rejected("ownership_mismatch");
        }
        let Some((language, text)) = self.recent_next(&e.keys, e.language, &e.text) else {
            return RecentReply::None;
        };
        let occurrence = e.id;
        let range = e.range;
        if !self.recent.room(text.len(), Some(occurrence), false) {
            return rejected("payload_limit");
        }
        let Some(caret) = range.location.checked_add(utf16_len(&text) as i64) else {
            return rejected("range_overflow");
        };
        let Some(id) = self.recent.id() else {
            self.recent.clear();
            return rejected("id_exhausted");
        };
        // A committed local replacement is not a logical native mark. Retire the adjacent
        // window without finalizing/learning it; learning belongs only to the receipt below.
        self.last_commit = None;
        self.recent.local = Some(PendingLocal {
            id,
            occurrence,
            range,
            text: text.clone(),
            language,
            before: observation,
        });
        RecentReply::Edit {
            id: id.to_string(),
            action: RecentEditAction::Insert,
            range,
            text,
            caret,
        }
    }

    fn recent_local_ack(
        &mut self,
        id: &str,
        observation: Option<CaptureObservation>,
    ) -> RecentReply {
        let Some(p) = &self.recent.local else {
            return rejected("stale_edit");
        };
        if parse_id(id) != Some(p.id) {
            return rejected("stale_edit");
        }
        let Some(e) = self.recent.entry(p.occurrence) else {
            return rejected("stale_occurrence");
        };
        let expected = format!("{}{}{}", e.left, p.text, e.boundary);
        let expected_range = RecentRange {
            location: p.before.range.location,
            length: utf16_len(&expected) as i64,
        };
        let caret = p.range.location.checked_add(utf16_len(&p.text) as i64);
        if !observation.as_ref().is_some_and(|o| {
            local_observation_valid(o)
                && o.range == expected_range
                && o.text == expected
                && Some(o.selected.location) == caret
                && o.selected.length == 0
        }) {
            self.recent.clear();
            return rejected("postflight_mismatch");
        }
        let p = self.recent.local.take().unwrap();
        let length = utf16_len(&p.text) as i64;
        if !self.recent_translate(p.occurrence, p.range, length) {
            self.recent.clear();
            return rejected("range_overflow");
        }
        let e = self
            .recent
            .entries
            .iter_mut()
            .find(|e| e.id == p.occurrence)
            .unwrap();
        let learning = if p.language != e.baseline && !e.local_recorded {
            e.local_recorded = true;
            Some((e.keys.clone(), e.baseline))
        } else {
            None
        };
        e.text = p.text;
        e.language = p.language;
        e.range.length = length;
        self.previous_language = Some(e.language.sentence_language());
        if let Some((keys, baseline)) = learning {
            // Per-occurrence settlement replaces ordinary last_recorded dedup here:
            // two retained identical words are two examples, toggling one word is not.
            self.engine.learn(&keys, p.language, Some(baseline));
        }
        RecentReply::Accepted
    }

    fn recent_next(
        &self,
        keys: &str,
        language: Language,
        text: &str,
    ) -> Option<(Language, String)> {
        // Exclude Japanese before next_with's clean-reading pruning. Filtering its result
        // afterward can remove Korean when English and Japanese form the clean pair.
        let languages = self
            .languages
            .filtered(|l| matches!(l, Language::English | Language::Korean))?;
        let engine_mixed = self.engine.render(keys, Language::Mixed) != keys;
        let mut next = language;
        for _ in 0..3 {
            next = next.next_with(keys, &languages, engine_mixed);
            let rendered = self.engine.render(keys, next);
            if rendered != text && valid_word(&rendered) {
                return Some((next, rendered));
            }
        }
        None
    }

    fn recent_delete_prepare(&mut self, snapshot: Snapshot) -> RecentReply {
        if !self.policy.enabled
            || self.paused
            || self.recent_busy()
            || !self.word.is_empty()
            || self.is_converting()
            || self.recent.capture.is_some()
            || !snapshot.valid()
            || snapshot.selected.length != 0
            || snapshot.marked.is_some()
        {
            self.recent.clear();
            return rejected("delete_preflight");
        }
        let caret = snapshot.selected.location;
        let Some(entry) = self.recent.entries.iter().find(|e| {
            e.ready
                && e.range.end().is_some_and(|end| {
                    end <= caret
                        && snapshot
                            .slice(RecentRange {
                                location: end,
                                length: caret - end,
                            })
                            .is_some_and(|run| run.chars().all(boundary))
                })
                && snapshot.slice(e.range) == Some(e.text.as_str())
                && edges(&snapshot, e, e.range)
        }) else {
            self.recent.clear();
            return rejected("delete_preflight");
        };
        let occurrence = entry.id;
        let Some(id) = self.recent.id() else {
            self.recent.clear();
            return rejected("id_exhausted");
        };
        self.recent.delete = Some(PendingDelete {
            id,
            occurrence,
            before: snapshot,
        });
        RecentReply::DeleteReady { id: id.to_string() }
    }

    fn recent_delete_ack(&mut self, id: &str, snapshot: Option<Snapshot>) -> RecentReply {
        let Some(pending) = self.recent.delete.as_ref() else {
            return rejected("stale_delete");
        };
        if parse_id(id) != Some(pending.id) {
            return rejected("stale_delete");
        }
        let valid = snapshot.as_ref().is_some_and(|after| {
            self.recent
                .entry(pending.occurrence)
                .is_some_and(|entry| delete_postflight(&pending.before, after, entry))
        });
        if !valid {
            self.recent.clear();
            return rejected("delete_postflight");
        }
        let pending = self.recent.delete.take().unwrap();
        let after = snapshot.unwrap();
        let entry = self.recent.entry(pending.occurrence).unwrap();
        let old_end = entry.range.end().unwrap();
        let entry_start = entry.range.location;
        let new_end = after.selected.location.min(old_end);
        let shortened = new_end < old_end;
        let prefix = after
            .slice(RecentRange {
                location: entry.range.location,
                length: new_end - entry.range.location,
            })
            .unwrap();
        let keys = if shortened && valid_word(prefix) {
            let mut found = None;
            let mut count = 0;
            for (index, _) in entry.keys.char_indices().skip(1) {
                let keys = &entry.keys[..index];
                if self.engine.render(keys, entry.language) == prefix {
                    count += 1;
                    found = Some(keys);
                }
            }
            if count == 1 {
                found.map(str::to_owned)
            } else {
                None
            }
        } else {
            None
        };
        let witness = boundary_witness(&after, new_end).unwrap();
        let old_payload = entry.payload();
        let new_payload = keys.as_ref().map_or(entry.keys.len(), String::len)
            + if shortened {
                prefix.len()
            } else {
                entry.text.len()
            }
            + entry.left.len()
            + witness.len();
        let keep = !shortened || keys.is_some();
        let occurrence = pending.occurrence;
        self.recent.entries.retain(|e| {
            (keep && e.id == occurrence)
                || (e.id != occurrence && e.range.end().is_some_and(|n| n <= entry_start))
        });
        if keep
            && !self.recent.room(
                new_payload.saturating_sub(old_payload),
                Some(occurrence),
                false,
            )
        {
            self.recent.entries.retain(|e| e.id != occurrence);
            self.recent.origin = None;
            return RecentReply::Accepted;
        }
        if keep {
            let entry = self
                .recent
                .entries
                .iter_mut()
                .find(|e| e.id == occurrence)
                .unwrap();
            if let Some(keys) = keys {
                entry.keys = keys;
                entry.text = prefix.to_owned();
                entry.range.length = new_end - entry.range.location;
                entry.baseline = entry.language;
            }
            entry.boundary = witness;
        }
        self.recent.origin = None;
        RecentReply::Accepted
    }

    fn recent_prepare(&mut self, action: RecentAction, snapshot: Snapshot) -> RecentReply {
        if self.recent.pending.is_some() || self.recent.local.is_some() {
            return rejected("edit_pending");
        }
        if !self.policy.enabled || self.paused {
            return rejected("inactive");
        }
        // Idle Open is plain Esc; idle Cycle is Shift+Esc. Once open, Cycle retains its
        // ordinary transaction meaning. No extra wire flag or alternate protocol is needed.
        let idle = self.recent.open.is_none();
        if idle && action == RecentAction::Open && self.policy.escape_to_app {
            return rejected("escape_to_app");
        }
        let action = if idle && action == RecentAction::Cycle {
            RecentAction::Open
        } else {
            action
        };
        if !snapshot.valid() {
            return rejected("invalid_snapshot");
        }
        if snapshot.selected.length != 0 {
            return rejected("selection");
        }
        if !self.word.is_empty() || self.is_converting() {
            return rejected("ordinary_composition");
        }
        let (occurrence, range, language, text) = if action == RecentAction::Open {
            if self.recent.open.is_some() {
                return rejected("already_open");
            }
            let caret = snapshot.selected.location;
            let Some(e) = self.recent.entries.iter().find(|e| {
                e.ready && e.range.location < caret && e.range.end().is_some_and(|end| caret <= end)
            }) else {
                return RecentReply::None;
            };
            // No retained candidate means no operation, even when a failed native edit left
            // a mark behind. Never mistake that unowned mark for a live core transaction.
            if snapshot.marked.is_some() {
                return rejected("foreign_mark");
            }
            if snapshot.slice(e.range) != Some(e.text.as_str()) || !edges(&snapshot, e, e.range) {
                self.recent.clear();
                return rejected("ownership_mismatch");
            }
            let Some((language, text)) = self.recent_next(&e.keys, e.language, &e.text) else {
                return RecentReply::None;
            };
            (e.id, e.range, language, text)
        } else {
            let Some(open) = &self.recent.open else {
                return RecentReply::None;
            };
            let Some(e) = self.recent.entry(open.occurrence) else {
                return rejected("stale_occurrence");
            };
            let range = RecentRange {
                location: e.range.location,
                length: utf16_len(&open.text) as i64,
            };
            if snapshot.marked != Some(range)
                || snapshot.selected
                    != (RecentRange {
                        location: range.end().unwrap(),
                        length: 0,
                    })
                || snapshot.slice(range) != Some(open.text.as_str())
                || !edges(&snapshot, e, range)
            {
                self.recent.clear();
                return rejected("active_mismatch");
            }
            let (language, text) = match action {
                RecentAction::Cycle => {
                    let Some(next) = self.recent_next(&e.keys, open.language, &open.text) else {
                        return RecentReply::None;
                    };
                    next
                }
                RecentAction::Confirm => (open.language, open.text.clone()),
                RecentAction::Cancel => (open.original_language, open.original.clone()),
                RecentAction::Open => unreachable!(),
            };
            (e.id, range, language, text)
        };
        // One preflight snapshot has its own fixed UTF-16 bound. Keeping its budget
        // separate ensures a shifted UTF-8 window cannot make an open mark unfinishable.
        let extra = text.len()
            + if action == RecentAction::Open {
                self.recent.entry(occurrence).unwrap().text.len() * 2
            } else {
                0
            };
        if !self.recent.room(extra, Some(occurrence), false) {
            return rejected("payload_limit");
        }
        let Some(id) = self.recent.id() else {
            self.recent.clear();
            return rejected("id_exhausted");
        };
        let Some(caret) = range.location.checked_add(utf16_len(&text) as i64) else {
            return rejected("range_overflow");
        };
        if snapshot
            .document_length
            .checked_sub(range.length)
            .and_then(|n| n.checked_add(utf16_len(&text) as i64))
            .is_none()
        {
            return rejected("range_overflow");
        }
        if action == RecentAction::Open {
            // The adjacent window is already settled when another ordinary event closes it.
            // Closing here prevents a later historical correction from being finalized twice.
            self.close_flip_window();
            let e = self.recent.entry(occurrence).unwrap();
            self.recent.open = Some(Open {
                occurrence,
                original: e.text.clone(),
                original_language: e.language,
                text: e.text.clone(),
                language: e.language,
            });
        }
        let edit_action = match action {
            RecentAction::Open | RecentAction::Cycle => RecentEditAction::Mark,
            RecentAction::Confirm | RecentAction::Cancel => RecentEditAction::Insert,
        };
        let reply = RecentReply::Edit {
            id: id.to_string(),
            action: edit_action,
            range,
            text: text.clone(),
            caret,
        };
        self.recent.pending = Some(Pending {
            id,
            action,
            range,
            text,
            language,
            before: snapshot,
        });
        reply
    }

    fn recent_ack(&mut self, id: &str, snapshot: Option<Snapshot>) -> RecentReply {
        let Some(p) = &self.recent.pending else {
            return rejected("stale_edit");
        };
        if parse_id(id) != Some(p.id) {
            return rejected("stale_edit");
        }
        if !snapshot.as_ref().is_some_and(|s| postflight(p, s)) {
            self.recent.clear();
            return rejected("postflight_mismatch");
        }
        let pending = self.recent.pending.take().unwrap();
        let mut open = self.recent.open.take().unwrap();
        let new_length = utf16_len(&pending.text) as i64;
        if !self.recent_translate(open.occurrence, pending.range, new_length) {
            self.recent.clear();
            return rejected("range_overflow");
        }
        if matches!(pending.action, RecentAction::Open | RecentAction::Cycle) {
            open.text = pending.text;
            open.language = pending.language;
            self.recent.open = Some(open);
        } else {
            let Some(e) = self
                .recent
                .entries
                .iter_mut()
                .find(|e| e.id == open.occurrence)
            else {
                self.recent.clear();
                return rejected("stale_occurrence");
            };
            if pending.action == RecentAction::Confirm && pending.text != open.original {
                // Occurrence/operation settlement, deliberately not global (keys,language) dedup.
                self.engine
                    .learn(&e.keys, pending.language, Some(e.baseline));
            }
            e.text = pending.text;
            e.language = pending.language;
            e.range.length = new_length;
            self.previous_language = Some(e.language.sentence_language());
        }
        RecentReply::Accepted
    }

    fn recent_translate(&mut self, occurrence: u64, old: RecentRange, new_length: i64) -> bool {
        let Some(end) = old.end() else { return false };
        let Some(delta) = new_length.checked_sub(old.length) else {
            return false;
        };
        for e in &mut self.recent.entries {
            if e.id == occurrence {
                continue;
            }
            let Some(e_end) = e.range.end() else {
                return false;
            };
            if e.range.location >= end {
                let Some(location) = e.range.location.checked_add(delta) else {
                    return false;
                };
                if location < 0 || location.checked_add(e.range.length).is_none() {
                    return false;
                }
                e.range.location = location;
            } else if e_end > old.location {
                e.ready = false;
            }
        }
        self.recent
            .entries
            .retain(|e| e.id == occurrence || e.ready);
        true
    }
}

/// A local window has an observed extent, never an inferred document extent.
fn local_observation_valid(o: &CaptureObservation) -> bool {
    o.range.end().is_some()
        && o.range.length > 0
        && o.range.length <= MAX_SNAPSHOT as i64
        && utf16_len(&o.text) as i64 == o.range.length
        && o.marked.is_none()
        && o.selected.length == 0
        && o.selected.location >= o.range.location
        && o.selected.location <= o.range.end().unwrap()
        && usize::try_from(o.selected.location - o.range.location)
            .ok()
            .is_some_and(|n| byte_at(&o.text, n).is_some())
}

fn local_extent(e: &Entry) -> Option<RecentRange> {
    if e.boundary.is_empty() || (e.range.location != 0 && e.left.is_empty()) {
        return None;
    }
    let location = e.range.location.checked_sub(utf16_len(&e.left) as i64)?;
    let length = (utf16_len(&e.left) as i64)
        .checked_add(e.range.length)?
        .checked_add(utf16_len(&e.boundary) as i64)?;
    let range = RecentRange { location, length };
    range.end()?;
    Some(range)
}

fn edges(snapshot: &Snapshot, e: &Entry, range: RecentRange) -> bool {
    let Some(end) = range.end() else { return false };
    let left_ok = if range.location == 0 {
        e.left.is_empty()
    } else {
        let length = utf16_len(&e.left) as i64;
        !e.left.is_empty()
            && range.location.checked_sub(length).is_some_and(|location| {
                snapshot.slice(RecentRange { location, length }) == Some(e.left.as_str())
            })
    };
    let right_ok = if !e.boundary.is_empty() {
        snapshot.slice(RecentRange {
            location: end,
            length: utf16_len(&e.boundary) as i64,
        }) == Some(e.boundary.as_str())
    } else if end == snapshot.document_length {
        true
    } else {
        let offset = end
            .checked_sub(snapshot.start)
            .and_then(|n| usize::try_from(n).ok());
        offset
            .and_then(|n| byte_at(&snapshot.text, n))
            .and_then(|byte| snapshot.text.get(byte..))
            .and_then(|s| s.chars().next())
            .is_some_and(boundary)
    };
    left_ok && right_ok
}

fn delete_postflight(before: &Snapshot, after: &Snapshot, entry: &Entry) -> bool {
    if !after.valid() || after.marked.is_some() || after.selected.length != 0 {
        return false;
    }
    let old_caret = before.selected.location;
    let caret = after.selected.location;
    let Some(delta) = old_caret.checked_sub(caret).filter(|n| *n > 0) else {
        return false;
    };
    if before.document_length.checked_sub(delta) != Some(after.document_length)
        || caret < entry.range.location
    {
        return false;
    }
    let Some(deleted) = before.slice(RecentRange {
        location: caret,
        length: delta,
    }) else {
        return false;
    };
    // Without a grapheme segmenter, accept one scalar or the well-defined CRLF cluster;
    // unknown multi-scalar clusters are conservatively retired rather than guessed.
    if deleted.chars().count() != 1 && deleted != "\r\n" {
        return false;
    }
    let end = entry.range.end().unwrap();
    if old_caret > end && caret < end {
        return false;
    }
    let new_end = end.min(caret);
    if boundary_witness(after, new_end).is_none() {
        return false;
    }
    let start = before.start.max(after.start);
    let prefix = RecentRange {
        location: start,
        length: caret - start,
    };
    if prefix.length < 0
        || start > entry.range.location
        || before.slice(prefix).is_none()
        || before.slice(prefix) != after.slice(prefix)
    {
        return false;
    }
    let Some(before_end) = before.end() else {
        return false;
    };
    let Some(after_end) = after.end() else {
        return false;
    };
    let Some(translated_end) = after_end.checked_add(delta) else {
        return false;
    };
    let suffix_end = before_end.min(translated_end);
    let suffix = RecentRange {
        location: old_caret,
        length: suffix_end - old_caret,
    };
    let shifted = RecentRange {
        location: caret,
        length: suffix.length,
    };
    suffix.length >= 0
        && before.slice(suffix).is_some()
        && before.slice(suffix) == after.slice(shifted)
        && (entry.range.location == 0 || start < entry.range.location)
        && (old_caret == before.document_length || suffix.length > 0)
}

fn boundary_witness(snapshot: &Snapshot, end: i64) -> Option<String> {
    if end == snapshot.document_length {
        return Some(String::new());
    }
    let offset = usize::try_from(end.checked_sub(snapshot.start)?).ok()?;
    let byte = byte_at(&snapshot.text, offset)?;
    let ch = snapshot.text.get(byte..)?.chars().next()?;
    boundary(ch).then(|| ch.to_string())
}

fn postflight(p: &Pending, after: &Snapshot) -> bool {
    if !after.valid() {
        return false;
    }
    let length = utf16_len(&p.text) as i64;
    let result = RecentRange {
        location: p.range.location,
        length,
    };
    let Some(caret) = result.end() else {
        return false;
    };
    let Some(old_end) = p.range.end() else {
        return false;
    };
    let Some(delta) = length.checked_sub(p.range.length) else {
        return false;
    };
    if p.before.document_length.checked_add(delta) != Some(after.document_length)
        || after.selected
            != (RecentRange {
                location: caret,
                length: 0,
            })
        || after.slice(result) != Some(p.text.as_str())
        || after.marked
            != match p.action {
                RecentAction::Open | RecentAction::Cycle => Some(result),
                RecentAction::Confirm | RecentAction::Cancel => None,
            }
    {
        return false;
    }
    // Compare the common bounded outside context in document coordinates, translating only
    // the suffix by the verified replacement delta. Both snapshots must cover the word and
    // its adjacent separator (or actual document edge), never a clipped word-only echo.
    let prefix_start = p.before.start.max(after.start);
    let prefix = RecentRange {
        location: prefix_start,
        length: p.range.location - prefix_start,
    };
    if prefix.length < 0 || p.before.slice(prefix) != after.slice(prefix) {
        return false;
    }
    let Some(before_end) = p.before.end() else {
        return false;
    };
    let Some(after_end) = after.end() else {
        return false;
    };
    let Some(translated_end) = after_end.checked_sub(delta) else {
        return false;
    };
    let suffix_end = before_end.min(translated_end);
    let suffix = RecentRange {
        location: old_end,
        length: suffix_end - old_end,
    };
    let translated = RecentRange {
        location: caret,
        length: suffix.length,
    };
    if suffix.length < 0 || p.before.slice(suffix) != after.slice(translated) {
        return false;
    }
    (p.range.location == 0 || prefix.length > 0)
        && (old_end == p.before.document_length || suffix.length > 0)
}
