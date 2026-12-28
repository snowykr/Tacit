//! Session preview + completion, separately from the decide-only timings.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::hint::black_box;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tacit_core::session::{
    CaptureObservation, CaptureStage, NoopClient, Range, RecentAction, RecentEditAction,
    RecentRange, RecentReply, RecentRequest, Snapshot, NOT_FOUND,
};
use tacit_core::{AppPolicies, History, InputSession, Key, Languages, LearningEngine, TextClient};

fn history(size: usize) -> Arc<History> {
    if size == 0 {
        return Arc::new(History::new(None));
    }
    let mut json = String::from("{\"words\":{");
    for i in 0..size {
        let word = match i {
            0 => "programming".to_string(),
            1 => "안녕하세요".to_string(),
            _ if i % 2 == 0 => {
                let n = i / 2;
                [n % 26, n / 26 % 26, n / 676 % 26, n / 17576 % 26]
                    .map(|n| char::from(b'a' + n as u8))
                    .iter()
                    .collect()
            }
            _ => format!(
                "{}가",
                char::from_u32('가' as u32 + (i / 2) as u32).unwrap()
            ),
        };
        if i != 0 {
            json.push(',');
        }
        write!(json, "\"{word}\":{}", if i < 2 { 100 } else { 2 + i % 7 }).unwrap();
    }
    json.push_str("}}");
    let path = std::env::temp_dir().join(format!(
        "tacit-session-perf-{}-{}.json",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::write(&path, json).unwrap();
    let history = Arc::new(History::new(Some(path.clone())));
    std::fs::remove_file(path).unwrap();
    assert_eq!(history.word_count(), size);
    history
}

pub fn run(languages: &Languages) {
    let engine = super::make_engine(None, languages);
    let mut metrics = Default::default();
    for size in [0, 1000, 20_000] {
        let history = history(size);
        for prefix in ["p", "pro", "ㄱ", "가", "안녀", "안녕ㅎ"] {
            let mut times = Vec::new();
            for round in 0..110 {
                let start = Instant::now();
                black_box(history.suggest(black_box(prefix)));
                if round >= 10 {
                    times.push(start.elapsed());
                }
            }
            super::latency(&mut metrics, &format!("history.{size}.{prefix}"), times);
        }
        let mut times = Vec::new();
        for round in 0..25 {
            for keys in [
                "programming",
                "githubdp",
                "dkssudgktpdy",
                "dhsmfdmsgoogledptj",
            ] {
                let mut session = InputSession::new(engine.clone(), AppPolicies::default(), false)
                    .with_history(history.clone());
                for ch in keys.chars() {
                    let start = Instant::now();
                    black_box(session.handle(Key::Letter(ch), &mut NoopClient));
                    black_box(session.suggestion());
                    if round >= 5 {
                        times.push(start.elapsed());
                    }
                }
            }
        }
        super::latency(&mut metrics, &format!("session.{size}"), times);
    }
    println!(
        "profile {} (NoopClient; preview + completion; no commit/disk writes)",
        languages.ids().join("+")
    );
    for (name, value) in metrics {
        println!("{name}\t{value:.3}");
    }
    recent_metrics(languages);
}

// FakeTextField has no public ranged-mark operation. This small strict editor uses the
// same UTF-16 storage, but rejects invalid ranges rather than clamping replacement bounds.
#[derive(Default)]
struct RecentDocument {
    text: Vec<u16>,
    selected: RecentRange,
    marked: Option<RecentRange>,
}

impl RecentDocument {
    fn read(&self, range: RecentRange) -> String {
        let start = usize::try_from(range.location).unwrap();
        let end = start
            .checked_add(usize::try_from(range.length).unwrap())
            .unwrap();
        String::from_utf16(self.text.get(start..end).unwrap()).unwrap()
    }

    fn replace(&mut self, range: RecentRange, text: &str, mark: bool) {
        // Reading first also rejects ranges splitting a surrogate pair.
        self.read(range);
        let start = usize::try_from(range.location).unwrap();
        let end = start
            .checked_add(usize::try_from(range.length).unwrap())
            .unwrap();
        let units: Vec<_> = text.encode_utf16().collect();
        let length = units.len() as i64;
        self.text.splice(start..end, units);
        self.selected = RecentRange {
            location: range.location + length,
            length: 0,
        };
        self.marked = (mark && length != 0).then_some(RecentRange {
            location: range.location,
            length,
        });
    }

    fn snapshot(&self) -> Snapshot {
        // ASCII/BMP synthetic documents only: these bounded windows never split a surrogate.
        let caret = usize::try_from(self.selected.location).unwrap();
        let start = caret.saturating_sub(2048);
        let end = caret.saturating_add(2048).min(self.text.len());
        Snapshot {
            document_length: self.text.len() as i64,
            start: start as i64,
            text: String::from_utf16(&self.text[start..end]).unwrap(),
            selected: self.selected,
            marked: self.marked,
        }
    }

    fn apply(&mut self, reply: RecentReply) -> String {
        let RecentReply::Edit {
            id,
            action,
            range,
            text,
            caret,
        } = reply
        else {
            panic!("expected real historical edit, got {reply:?}");
        };
        self.replace(range, &text, action == RecentEditAction::Mark);
        assert_eq!(
            self.selected,
            RecentRange {
                location: caret,
                length: 0
            }
        );
        id
    }
}

impl TextClient for RecentDocument {
    fn set_marked_text(&mut self, text: &str) {
        self.replace(self.marked.unwrap_or(self.selected), text, true);
    }

    fn insert_text(&mut self, text: &str, replacing: Option<Range>) {
        let target = replacing
            .map(|r| RecentRange {
                location: r.location as i64,
                length: r.length as i64,
            })
            .unwrap_or(self.marked.unwrap_or(self.selected));
        self.replace(target, text, false);
    }

    fn selected_range(&self) -> Range {
        Range {
            location: self.selected.location as usize,
            length: self.selected.length as usize,
        }
    }

    fn marked_range(&self) -> Range {
        self.marked
            .map(|r| Range {
                location: r.location as usize,
                length: r.length as usize,
            })
            .unwrap_or(Range {
                location: NOT_FOUND,
                length: 0,
            })
    }

    fn text_in(&self, range: Range) -> Option<String> {
        let end = range.location.checked_add(range.length)?;
        String::from_utf16(self.text.get(range.location..end)?).ok()
    }
}

struct RecentWorkload {
    session: InputSession,
    document: RecentDocument,
    enabled: bool,
}

impl RecentWorkload {
    fn new(engine: Arc<LearningEngine>, enabled: bool) -> Self {
        let mut session = InputSession::new(engine, AppPolicies::default(), true);
        assert_eq!(
            session.recent_request(RecentRequest::Enable { enabled }),
            if enabled {
                RecentReply::Accepted
            } else {
                RecentReply::Disabled
            }
        );
        Self {
            session,
            document: RecentDocument::default(),
            enabled,
        }
    }

    fn capture(&mut self, stage: CaptureStage) -> Duration {
        let start = Instant::now();
        let RecentReply::Capture {
            id,
            range,
            text,
            boundary,
            stage: actual,
            ..
        } = self.session.recent_request(RecentRequest::Capture)
        else {
            panic!("missing capture")
        };
        assert_eq!(actual, stage);
        assert_eq!(self.document.read(range), text);
        let range = RecentRange {
            length: range.length
                + if stage == CaptureStage::Boundary {
                    boundary.encode_utf16().count() as i64
                } else {
                    0
                },
            ..range
        };
        let observation = CaptureObservation {
            range,
            text: self.document.read(range),
            selected: self.document.selected,
            marked: self.document.marked,
        };
        assert_eq!(
            self.session.recent_request(RecentRequest::CaptureAck {
                id,
                stage,
                observation: Some(observation),
            }),
            RecentReply::Accepted
        );
        start.elapsed()
    }

    fn word(&mut self, keys: &str) -> (RecentRange, [Duration; 2]) {
        let location = self.document.selected.location;
        for ch in keys.chars() {
            assert!(self.session.handle(Key::Letter(ch), &mut self.document));
        }
        assert!(!self.session.handle(Key::Printable(' '), &mut self.document));
        let range = RecentRange {
            location,
            length: self.document.selected.location - location,
        };
        let word = if self.enabled {
            self.capture(CaptureStage::Word)
        } else {
            Duration::ZERO
        };
        // The host, not the IME, inserts the passed-through delimiter. Boundary readback is
        // the next event, before another ordinary key is dispatched.
        self.document.insert_text(" ", None);
        let boundary = if self.enabled {
            self.capture(CaptureStage::Boundary)
        } else {
            Duration::ZERO
        };
        (range, [word, boundary])
    }

    fn prepare(&mut self, action: RecentAction) -> RecentReply {
        self.session.recent_request(RecentRequest::Prepare {
            action,
            snapshot: self.document.snapshot(),
        })
    }

    fn apply_ack(&mut self, reply: RecentReply) {
        let id = self.document.apply(reply);
        assert_eq!(
            self.session.recent_request(RecentRequest::Ack {
                id,
                snapshot: Some(self.document.snapshot()),
            }),
            RecentReply::Accepted
        );
    }

    fn edit(&mut self, action: RecentAction) {
        let reply = self.prepare(action);
        self.apply_ack(reply);
    }
}

fn recent_metrics(languages: &Languages) {
    const ROUNDS: usize = 48;
    const WARMUP: usize = 8;
    const RETAINED_CAP: usize = 20;
    let engine = super::make_engine(None, languages);
    let mut samples: BTreeMap<String, Vec<Duration>> = BTreeMap::new();
    for seeded in [0, RETAINED_CAP] {
        for enabled in [false, true] {
            let label = format!(
                "recent.commit.{}.seed_words_{seeded}.retained_{}",
                if enabled { "enabled" } else { "disabled" },
                if enabled { seeded } else { 0 }
            );
            for round in 0..ROUNDS {
                let mut rig = RecentWorkload::new(engine.clone(), enabled);
                for _ in 0..seeded {
                    rig.word("hello");
                }
                let start = Instant::now();
                let (range, captures) = black_box(rig.word("hello"));
                let elapsed = start.elapsed();
                assert_eq!(rig.document.read(range), "hello");
                assert_eq!(rig.document.marked, None);
                assert_eq!(rig.document.text.len(), (seeded + 1) * 6);
                if round >= WARMUP {
                    samples.entry(label.clone()).or_default().push(elapsed);
                    if enabled {
                        for (stage, elapsed) in ["word", "boundary"].into_iter().zip(captures) {
                            samples
                                .entry(format!(
                                    "recent.capture_{stage}_ack.initial_retained_{seeded}"
                                ))
                                .or_default()
                                .push(elapsed);
                        }
                        if seeded == RETAINED_CAP {
                            samples
                                .entry("recent.eviction.commit_21".into())
                                .or_default()
                                .push(elapsed);
                        }
                    }
                }
            }
        }
    }

    let mut rig = RecentWorkload::new(engine, true);
    let mut ranges = Vec::new();
    let mut known_payload = 0;
    for index in 0..=RETAINED_CAP {
        let (range, _) = rig.word("hello");
        // Known committed-entry string lengths only, not allocation capacity/metadata/RSS.
        known_payload +=
            "hello".len() + rig.document.read(range).len() + usize::from(index != 0) + 1;
        ranges.push(range);
    }
    known_payload -= "hello".len() * 2 + 1; // evicted first word had no left boundary
    assert_eq!(known_payload, 240);
    rig.document.selected = RecentRange {
        location: 1,
        length: 0,
    };
    assert_eq!(rig.prepare(RecentAction::Open), RecentReply::None);
    // Prove all twenty surviving occurrences, not merely a nominal count constant.
    for range in &ranges[1..] {
        rig.document.selected = RecentRange {
            location: range.location + 1,
            length: 0,
        };
        rig.edit(RecentAction::Open);
        rig.edit(RecentAction::Cancel);
    }
    let original = rig.document.text.clone();
    for round in 0..ROUNDS {
        rig.document.selected = RecentRange {
            location: ranges[1].location + 1,
            length: 0,
        };
        for (label, action) in [
            ("open", RecentAction::Open),
            ("cycle", RecentAction::Cycle),
            ("cancel", RecentAction::Cancel),
        ] {
            let before = rig.document.text.clone();
            let start = Instant::now();
            let reply = black_box(rig.prepare(action));
            let prepare = start.elapsed();
            let start = Instant::now();
            rig.apply_ack(reply);
            let apply_ack = start.elapsed();
            if action != RecentAction::Cancel {
                assert_ne!(rig.document.text, before);
                assert!(rig.document.marked.is_some());
            }
            if round >= WARMUP {
                samples
                    .entry(format!("recent.{label}.prepare.retained_20"))
                    .or_default()
                    .push(prepare);
                samples
                    .entry(format!("recent.{label}.apply_ack.retained_20"))
                    .or_default()
                    .push(apply_ack);
            }
        }
        assert_eq!(rig.document.text, original);
        assert_eq!(rig.document.marked, None);
        assert_eq!(
            rig.document.selected,
            RecentRange {
                location: ranges[1].location + ranges[1].length,
                length: 0,
            }
        );
        assert!(!rig.session.recent_busy());
    }
    println!("recent synthetic EN/KO-family committed typing; in-memory learning; strict UTF-16 editor; no corpus switching or disk writes in timed regions");
    println!("recent bounds: retained=20 (21st evicts oldest); estimated known committed-entry string payload high-water={known_payload} bytes for hello workload; not allocator bytes or RSS");
    let mut metrics = Default::default();
    for (name, times) in samples {
        super::latency(&mut metrics, &name, times);
    }
    for (name, value) in metrics {
        println!("{name}\t{value:.3}");
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn fixture_has_the_requested_words_and_completes_both_languages() {
        let history = super::history(20_000);
        assert_eq!(history.suggest("pro").as_deref(), Some("programming"));
        assert_eq!(history.suggest("안녀").as_deref(), Some("안녕하세요"));
    }
}
