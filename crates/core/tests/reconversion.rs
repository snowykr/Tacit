//! Document-relative reconversion uses explicit native receipts, never ordinary edit echoes.
use std::sync::Arc;

use tacit_core::session::{
    CaptureObservation, CaptureStage, Range, RecentAction, RecentEditAction, RecentRange,
    RecentReply, RecentRequest, Snapshot, NOT_FOUND,
};
use tacit_core::{
    AppPolicies, Decision, DecisionContext, DecisionEngine, EnglishModel, HeuristicEngine,
    InputSession, Key, Language, LearningEngine, SplittingEngine, TextClient,
};

#[derive(Default)]
struct Document {
    text: String,
    selected: RecentRange,
    marked: Option<RecentRange>,
}

fn range(location: i64, length: i64) -> RecentRange {
    RecentRange { location, length }
}

impl Document {
    fn read(&self, r: RecentRange) -> String {
        let units: Vec<_> = self.text.encode_utf16().collect();
        String::from_utf16(&units[r.location as usize..(r.location + r.length) as usize]).unwrap()
    }

    fn replace(&mut self, r: RecentRange, text: &str, mark: bool) {
        let mut units: Vec<_> = self.text.encode_utf16().collect();
        units.splice(
            r.location as usize..(r.location + r.length) as usize,
            text.encode_utf16(),
        );
        self.text = String::from_utf16(&units).unwrap();
        let length = text.encode_utf16().count() as i64;
        self.selected = range(r.location + length, 0);
        self.marked = mark.then_some(range(r.location, length));
    }

    fn snapshot(&self) -> Snapshot {
        Snapshot {
            document_length: self.text.encode_utf16().count() as i64,
            start: 0,
            text: self.text.clone(),
            selected: self.selected,
            marked: self.marked,
        }
    }

    fn observe(&self, r: RecentRange) -> CaptureObservation {
        CaptureObservation {
            range: r,
            text: self.read(r),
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
            panic!("expected edit, got {reply:?}");
        };
        self.replace(range, &text, action == RecentEditAction::Mark);
        assert_eq!(self.selected, super_range(caret));
        id
    }
}

fn super_range(caret: i64) -> RecentRange {
    range(caret, 0)
}

impl TextClient for Document {
    fn set_marked_text(&mut self, text: &str) {
        self.replace(self.marked.unwrap_or(self.selected), text, !text.is_empty());
    }
    fn insert_text(&mut self, text: &str, replacing: Option<Range>) {
        let target = replacing
            .map(|r| range(r.location as i64, r.length as i64))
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
    fn text_in(&self, r: Range) -> Option<String> {
        let units: Vec<_> = self.text.encode_utf16().collect();
        let end = r.location.checked_add(r.length)?;
        String::from_utf16(units.get(r.location..end)?).ok()
    }
}

struct Rig {
    session: InputSession,
    doc: Document,
    engine: Arc<LearningEngine>,
}

impl Rig {
    fn with_engine(engine: Arc<LearningEngine>) -> Self {
        let mut session = InputSession::new(engine.clone(), AppPolicies::default(), true);
        assert_eq!(
            session.recent_request(RecentRequest::Enable { enabled: true }),
            RecentReply::Accepted
        );
        Self {
            session,
            doc: Document::default(),
            engine,
        }
    }
    fn new() -> Self {
        Self::with_engine(Arc::new(LearningEngine::new(
            Box::new(SplittingEngine::new(
                Box::new(HeuristicEngine::new()),
                EnglishModel::shared(),
            )),
            None,
        )))
    }
    fn word(&mut self, keys: &str) -> String {
        for ch in keys.chars() {
            assert!(self.session.handle(Key::Letter(ch), &mut self.doc));
        }
        assert!(!self.session.handle(Key::Printable(' '), &mut self.doc));
        let id = self.capture(CaptureStage::Word);
        self.doc.insert_text(" ", None);
        assert_eq!(self.capture(CaptureStage::Boundary), id);
        id
    }
    fn capture(&mut self, expected_stage: CaptureStage) -> String {
        let RecentReply::Capture {
            id,
            occurrence,
            range,
            text,
            boundary,
            stage,
        } = self.session.recent_request(RecentRequest::Capture)
        else {
            panic!("missing capture")
        };
        assert_eq!(stage, expected_stage);
        let read = range_with_boundary(range, &boundary, stage);
        assert_eq!(self.doc.read(range), text);
        let observation = self.doc.observe(read);
        assert_eq!(
            self.session.recent_request(RecentRequest::CaptureAck {
                id: id.clone(),
                stage,
                observation: Some(observation),
            }),
            RecentReply::Accepted
        );
        occurrence
    }
    fn prepare(&mut self, action: RecentAction) -> RecentReply {
        self.session.recent_request(RecentRequest::Prepare {
            action,
            snapshot: self.doc.snapshot(),
        })
    }
    fn edit(&mut self, action: RecentAction) -> String {
        let reply = self.prepare(action);
        let id = self.doc.apply(reply);
        assert_eq!(
            self.session.recent_request(RecentRequest::Ack {
                id: id.clone(),
                snapshot: Some(self.doc.snapshot()),
            }),
            RecentReply::Accepted
        );
        id
    }
}

#[test]
fn idle_commit_settles_preboundary_choice_only_after_capture_and_once() {
    for return_to_origin in [false, true] {
        let mut r = Rig::new();
        for ch in "gksrmf".chars() {
            assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
        }
        assert!(r.session.handle(Key::Cycle, &mut r.doc));
        assert_eq!(r.doc.text, "gksrmf");
        assert!(!r.session.handle(Key::Printable(' '), &mut r.doc));
        r.capture(CaptureStage::Word);
        assert_eq!(
            r.session.recent_request(RecentRequest::IdleCommit),
            RecentReply::Accepted
        );
        assert!(r.engine.pending().is_empty());
        assert!(r.session.has_flip_window());
        r.doc.insert_text(" ", None);
        r.capture(CaptureStage::Boundary);
        if return_to_origin {
            assert!(r.session.handle(Key::Cycle, &mut r.doc));
            assert_eq!(r.doc.text, "한글 ");
            r.capture(CaptureStage::Boundary);
        }
        assert_eq!(
            r.session.recent_request(RecentRequest::IdleCommit),
            RecentReply::Accepted
        );
        assert_eq!(r.engine.pending().is_empty(), return_to_origin);
        let pending = r.engine.pending();
        assert_eq!(
            r.session.recent_request(RecentRequest::IdleCommit),
            RecentReply::Accepted
        );
        r.session.commit(&mut r.doc);
        drop(r.session);
        assert_eq!(r.engine.pending(), pending);
    }
}

fn local_window(r: &mut Rig) -> RecentRange {
    let RecentReply::LocalTarget { range } = r.session.recent_request(RecentRequest::LocalRead {
        selected: r.doc.selected,
    }) else {
        panic!("missing local target")
    };
    range
}

fn local_cycle(r: &mut Rig) -> String {
    let window = local_window(r);
    let reply = r.session.recent_request(RecentRequest::LocalPrepare {
        observation: r.doc.observe(window),
    });
    let RecentReply::Edit {
        range: replaced,
        ref text,
        action,
        ..
    } = reply
    else {
        panic!("missing local proposal: {reply:?}")
    };
    assert_eq!(action, RecentEditAction::Insert);
    let result = range(
        window.location,
        window.length - replaced.length + text.encode_utf16().count() as i64,
    );
    let id = r.doc.apply(reply);
    assert_eq!(
        r.session.recent_request(RecentRequest::LocalAck {
            id: id.clone(),
            observation: Some(r.doc.observe(result)),
        }),
        RecentReply::Accepted
    );
    id
}

#[test]
fn local_words_preserve_real_prefix_suffix_and_emoji_without_document_extent() {
    for keys in ["dkssud", "gksrmf", "hello", "world"] {
        let mut r = Rig::new();
        r.doc.text = "앞😀 ".into();
        r.doc.selected = range(r.doc.text.encode_utf16().count() as i64, 0);
        let start = r.doc.selected.location;
        r.word(keys);
        let original = r.doc.text.clone();
        r.doc.text.push_str("뒤🚀 suffix");
        // The caret may be at word end or immediately after its witnessed host Space.
        for after_space in [true, false] {
            if !after_space {
                r.doc.selected.location -= 1;
            }
            local_cycle(&mut r);
            assert!(r.doc.text.starts_with("앞😀 "));
            assert!(r.doc.text.ends_with(" 뒤🚀 suffix"));
            assert_eq!(r.doc.marked, None);
            assert!(r.doc.selected.location > start);
            if !after_space {
                assert_eq!(r.doc.text, format!("{original}뒤🚀 suffix"));
            }
            // Next correction starts at the current word end, before the preserved Space.
            r.doc.selected.location += 1;
        }
    }
}

#[test]
fn delayed_combined_receipt_proves_word_and_space_with_guarded_left_only() {
    for moved_left in [false, true] {
        let mut r = Rig::new();
        for ch in "gksrmf".chars() {
            assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
        }
        assert!(!r.session.handle(Key::Printable(' '), &mut r.doc));
        let RecentReply::Capture {
            id,
            range: word,
            stage,
            ..
        } = r.session.recent_request(RecentRequest::Capture)
        else {
            panic!()
        };
        assert_eq!(stage, CaptureStage::Word); // No successful immediate Word receipt.
        r.doc.insert_text(" ", None);
        if moved_left {
            r.doc.selected.location -= 1;
        }
        let observation = r.doc.observe(range(word.location, word.length + 1));
        assert_eq!(
            r.session.recent_request(RecentRequest::CaptureCommitted {
                id,
                moved_left,
                observation,
            }),
            RecentReply::Accepted
        );
        local_cycle(&mut r);
        assert_eq!(r.doc.text, "gksrmf ");
    }
    let mut r = Rig::new();
    for ch in "dkssud".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.handle(Key::Printable(' '), &mut r.doc);
    let RecentReply::Capture {
        id, range: word, ..
    } = r.session.recent_request(RecentRequest::Capture)
    else {
        panic!()
    };
    r.doc.insert_text(" ", None);
    r.doc.selected.location -= 1;
    assert!(matches!(
        r.session.recent_request(RecentRequest::CaptureCommitted {
            id,
            moved_left: false,
            observation: r.doc.observe(range(word.location, word.length + 1)),
        }),
        RecentReply::Rejected { .. }
    ));
    assert!(r.engine.pending().is_empty());
}

#[test]
fn local_refuses_changed_word_witnesses_selection_foreign_mark_and_stale_receipts() {
    for failure in ["word", "left", "right", "selection", "mark", "range"] {
        let mut r = Rig::new();
        r.doc.text = "😀 ".into();
        r.doc.selected = range(3, 0);
        r.word("dkssud");
        let window = local_window(&mut r);
        let mut observation = r.doc.observe(window);
        match failure {
            "word" => observation.text = " 안냥 ".into(),
            "left" => observation.text = ".안녕 ".into(),
            "right" => observation.text = " 안녕!".into(),
            "selection" => observation.selected.length = 1,
            "mark" => observation.marked = Some(range(3, 2)),
            _ => observation.range.location += 1,
        }
        let reply = r
            .session
            .recent_request(RecentRequest::LocalPrepare { observation });
        assert!(!matches!(reply, RecentReply::Edit { .. }), "{failure}");
        assert!(r.engine.pending().is_empty());
    }
    for failure in [
        "word",
        "left",
        "right",
        "selection",
        "mark",
        "null",
        "invalidate",
        "stale",
    ] {
        let mut r = Rig::new();
        r.doc.text = "😀 ".into();
        r.doc.selected = range(3, 0);
        r.word("dkssud");
        let window = local_window(&mut r);
        let reply = r.session.recent_request(RecentRequest::LocalPrepare {
            observation: r.doc.observe(window),
        });
        let id = r.doc.apply(reply);
        let result = range(2, 8); // witnessed space + dkssud + space
        let mut observation = r.doc.observe(result);
        match failure {
            "word" => observation.text = " dkssux ".into(),
            "left" => observation.text = ".dkssud ".into(),
            "right" => observation.text = " dkssud!".into(),
            "selection" => observation.selected.location += 1,
            "mark" => observation.marked = Some(range(3, 6)),
            "invalidate" => {
                r.session.recent_request(RecentRequest::Invalidate);
            }
            _ => {}
        }
        let reply = r.session.recent_request(RecentRequest::LocalAck {
            id: if failure == "stale" {
                "999999".into()
            } else {
                id
            },
            observation: (failure != "null").then_some(observation),
        });
        assert!(matches!(reply, RecentReply::Rejected { .. }), "{failure}");
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
    }
}

#[test]
fn local_repeat_is_one_occurrence_not_repeated_learning_examples() {
    let root = std::env::temp_dir().join(format!("tacit-local-repeat-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("lexicon.json");
    let _ = std::fs::remove_file(&path);
    let engine = Arc::new(LearningEngine::new(
        Box::new(SplittingEngine::new(
            Box::new(HeuristicEngine::new()),
            EnglishModel::shared(),
        )),
        Some(path),
    ));
    let mut r = Rig::with_engine(engine);
    r.word("dkssud");
    let window = local_window(&mut r);
    let observation = r.doc.observe(window);
    let proposal = r.session.recent_request(RecentRequest::LocalPrepare {
        observation: observation.clone(),
    });
    assert!(matches!(
        r.session
            .recent_request(RecentRequest::LocalPrepare { observation }),
        RecentReply::Rejected { .. }
    ));
    assert!(r.engine.pending().is_empty());
    let id = r.doc.apply(proposal);
    let receipt = r.doc.observe(range(0, 7));
    assert_eq!(
        r.session.recent_request(RecentRequest::LocalAck {
            id: id.clone(),
            observation: Some(receipt.clone())
        }),
        RecentReply::Accepted
    );
    let once = r.engine.pending();
    assert_eq!(once.get("dkssud"), Some(&Language::English));
    assert!(matches!(
        r.session.recent_request(RecentRequest::LocalAck {
            id,
            observation: Some(receipt)
        }),
        RecentReply::Rejected { .. }
    ));
    for _ in 0..12 {
        local_cycle(&mut r);
        assert_eq!(
            r.engine.pending(),
            once,
            "baseline return and alternation do not add examples"
        );
        assert!(r.engine.learned().is_empty());
    }
    drop(r);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn distinct_retained_identical_occurrences_are_distinct_learning_examples() {
    // LearningEngine intentionally reloads an empty store for each stateless learn(None).
    // Promotion requires the same real persisted store used by production.
    let root = std::env::temp_dir().join(format!("tacit-local-distinct-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("lexicon.json");
    let _ = std::fs::remove_file(&path);
    let engine = Arc::new(LearningEngine::new(
        Box::new(SplittingEngine::new(
            Box::new(HeuristicEngine::new()),
            EnglishModel::shared(),
        )),
        Some(path),
    ));
    let mut r = Rig::with_engine(engine);
    r.word("dkssud");
    r.word("dkssud");
    assert_eq!(r.doc.text, "안녕 안녕 ");
    r.doc.selected = range(2, 0);
    local_cycle(&mut r);
    assert_eq!(r.engine.pending().get("dkssud"), Some(&Language::English));
    assert!(r.engine.learned().is_empty());
    r.doc.selected = range(9, 0); // second occurrence translated by the first edit
    local_cycle(&mut r);
    assert_eq!(r.doc.text, "dkssud dkssud ");
    assert_eq!(r.engine.learned().get("dkssud"), Some(&Language::English));
    drop(r);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn local_terminal_word_never_infers_end_of_document_from_a_short_read() {
    let mut r = Rig::new();
    for ch in "dkssud".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    assert!(r.session.end_composition(&mut r.doc));
    r.capture(CaptureStage::Word);
    assert_eq!(
        r.session.recent_request(RecentRequest::LocalRead {
            selected: r.doc.selected
        }),
        RecentReply::None
    );
    assert!(r.engine.pending().is_empty());
}

fn delimiter_ticket(r: &mut Rig, right_units: i64) -> (String, RecentRange) {
    let RecentReply::LocalTarget { range: window } =
        r.session.recent_request(RecentRequest::DelimiterRead {
            selected: r.doc.selected,
        })
    else {
        panic!("missing adjacent owned delimiter")
    };
    let before = r.doc.observe(window);
    let right = (right_units > 0).then(|| {
        r.doc
            .observe(range(window.location, window.length + right_units))
    });
    let RecentReply::DeleteReady { id } =
        r.session.recent_request(RecentRequest::DelimiterPrepare {
            observation: before,
            right,
        })
    else {
        panic!("missing delimiter receipt")
    };
    (id, range(window.location, window.length - 1 + right_units))
}

#[test]
fn leading_bom_is_an_exact_witness_not_a_general_word_boundary() {
    let mut r = Rig::new();
    r.doc.insert_text("\u{feff}", None);
    r.word("gksrmf");
    let caret = r.doc.selected.location;
    let (id, window) = delimiter_ticket(&mut r, 0);
    assert_eq!(window.location, 0);
    r.doc.replace(range(caret - 1, 1), "", false);
    assert_eq!(
        r.session.recent_request(RecentRequest::DelimiterAck {
            id,
            observation: Some(r.doc.observe(window))
        }),
        RecentReply::Accepted
    );
    local_cycle(&mut r);
    assert_eq!(r.doc.text, "\u{feff}gksrmf");
    assert_eq!(r.doc.selected, range(7, 0));

    for prefix in [
        "x\u{feff}",
        "\u{feff}\u{feff}",
        "\u{200b}",
        "x\u{200b}",
        "\u{200c}",
        "\u{200d}",
        "\u{2060}",
        "\u{2063}",
    ] {
        let mut refused = Rig::new();
        refused.doc.insert_text(prefix, None);
        for ch in "gksrmf".chars() {
            assert!(refused.session.handle(Key::Letter(ch), &mut refused.doc));
        }
        assert!(!refused
            .session
            .handle(Key::Printable(' '), &mut refused.doc));
        assert_eq!(
            refused.session.recent_request(RecentRequest::Capture),
            RecentReply::None,
            "{prefix:?}"
        );
        assert!(refused.engine.pending().is_empty());
        assert!(refused.engine.learned().is_empty());
    }
}

fn pending_marker_capture(r: &mut Rig, prefix: &str, acknowledge_word: bool) -> (String, String) {
    r.doc.insert_text(prefix, None);
    for ch in "gksrmf".chars() {
        assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
    }
    assert!(!r.session.handle(Key::Printable(' '), &mut r.doc));
    let RecentReply::Capture {
        id,
        occurrence,
        range: word,
        text,
        stage,
        ..
    } = r.session.recent_request(RecentRequest::Capture)
    else {
        panic!("missing marker capture")
    };
    assert_eq!(word, range(1, 2));
    assert_eq!(text, "한글");
    assert_eq!(stage, CaptureStage::Word);
    if acknowledge_word {
        assert_eq!(r.capture(CaptureStage::Word), occurrence);
    }
    r.doc.insert_text(" ", None);
    (id, occurrence)
}

fn retire_marker_observation(r: &mut Rig) -> CaptureObservation {
    r.doc.replace(range(0, 1), "", false);
    r.doc.selected = range(3, 0);
    r.doc.observe(range(0, 3))
}

#[test]
fn exact_leading_marker_retirement_preserves_normal_and_delimiter_local_cycles() {
    for delimiter in [false, true] {
        for suffix in ["", "tail🚀"] {
            let mut r = Rig::new();
            let (id, _) = pending_marker_capture(&mut r, "\u{feff}", true);
            let pending = r.session.recent_request(RecentRequest::Capture);
            assert_eq!(
                r.session
                    .recent_request(RecentRequest::CaptureMarkerRead { id: id.clone() }),
                RecentReply::LocalTarget { range: range(0, 3) }
            );
            assert_eq!(r.session.recent_request(RecentRequest::Capture), pending);
            let observation = retire_marker_observation(&mut r);
            r.doc.text.push_str(suffix);
            let before = r.doc.text.clone();
            assert_eq!(
                r.session
                    .recent_request(RecentRequest::CaptureRetireMarker { id, observation }),
                RecentReply::Accepted
            );
            assert_eq!(r.doc.text, before);
            assert_eq!(r.doc.selected, range(3, 0));
            assert_eq!(
                r.session.recent_request(RecentRequest::Capture),
                RecentReply::None
            );
            assert!(r.engine.pending().is_empty());
            assert!(r.engine.learned().is_empty());
            assert_eq!(local_window(&mut r), range(0, 3));
            let space = if delimiter {
                let (id, window) = delimiter_ticket(&mut r, 0);
                r.doc.replace(range(2, 1), "", false); // The original real host Backspace.
                assert_eq!(
                    r.session.recent_request(RecentRequest::DelimiterAck {
                        id,
                        observation: Some(r.doc.observe(window)),
                    }),
                    RecentReply::Accepted
                );
                ""
            } else {
                assert!(!r.session.handle(Key::Left, &mut r.doc));
                r.doc.selected = range(2, 0); // The original real host Left.
                " "
            };
            local_cycle(&mut r);
            assert_eq!(r.doc.text, format!("gksrmf{space}{suffix}"));
            local_cycle(&mut r);
            assert_eq!(r.doc.text, format!("한글{space}{suffix}"));
            assert_eq!(r.doc.marked, None);
        }
    }
}

#[test]
fn marker_retirement_preserves_adjacent_keys_language_and_occurrence() {
    let mut r = Rig::new();
    let (id, occurrence) = pending_marker_capture(&mut r, "\u{feff}", true);
    let observation = retire_marker_observation(&mut r);
    assert_eq!(
        r.session
            .recent_request(RecentRequest::CaptureRetireMarker {
                id: id.clone(),
                observation: observation.clone(),
            }),
        RecentReply::Accepted
    );
    assert!(r.session.handle(Key::Cycle, &mut r.doc));
    assert_eq!(r.doc.text, "gksrmf ");
    let newer = r.session.recent_request(RecentRequest::Capture);
    let RecentReply::Capture {
        id: ref newer_id,
        occurrence: ref same_occurrence,
        range: word,
        stage,
        ..
    } = newer
    else {
        panic!("missing adjacent flip receipt")
    };
    assert_ne!(*newer_id, id);
    assert_eq!(*same_occurrence, occurrence);
    assert_eq!(word, range(0, 6));
    assert_eq!(stage, CaptureStage::Boundary);
    assert!(matches!(
        r.session
            .recent_request(RecentRequest::CaptureRetireMarker { id, observation }),
        RecentReply::Rejected { .. }
    ));
    assert_eq!(r.session.recent_request(RecentRequest::Capture), newer);
    assert!(r.engine.pending().is_empty());
    assert!(r.engine.learned().is_empty());
    assert_eq!(r.capture(CaptureStage::Boundary), occurrence);
}

#[test]
fn marker_retirement_rejects_unacknowledged_word_and_non_marker_origin_without_learning() {
    for (prefix, acknowledge_word) in [("\u{feff}", false), (" ", true), (".", true)] {
        let mut r = Rig::new();
        let (id, _) = pending_marker_capture(&mut r, prefix, acknowledge_word);
        let pending = r.session.recent_request(RecentRequest::Capture);
        assert_eq!(
            r.session
                .recent_request(RecentRequest::CaptureMarkerRead { id: id.clone() }),
            RecentReply::None
        );
        assert_eq!(r.session.recent_request(RecentRequest::Capture), pending);
        assert!(r.session.has_flip_window());
        let observation = retire_marker_observation(&mut r);
        let before = r.doc.text.clone();
        assert!(matches!(
            r.session
                .recent_request(RecentRequest::CaptureRetireMarker { id, observation }),
            RecentReply::Rejected { .. }
        ));
        assert_eq!(r.doc.text, before);
        assert_eq!(
            r.session.recent_request(RecentRequest::Capture),
            RecentReply::None
        );
        assert!(!r.session.has_flip_window());
        assert_eq!(
            r.session.recent_request(RecentRequest::LocalRead {
                selected: r.doc.selected,
            }),
            RecentReply::None
        );
        assert!(!r.session.handle(Key::Cycle, &mut r.doc));
        assert_eq!(r.doc.text, before);
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
    }
}

#[test]
fn marker_retirement_requires_an_original_ascii_space_boundary() {
    for boundary in ['!', '\u{3000}'] {
        let mut r = Rig::new();
        r.doc.insert_text("\u{feff}", None);
        for ch in "gksrmf".chars() {
            assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
        }
        assert!(!r.session.handle(Key::Printable(boundary), &mut r.doc));
        r.capture(CaptureStage::Word);
        r.doc.insert_text(&boundary.to_string(), None);
        let RecentReply::Capture { id, .. } = r.session.recent_request(RecentRequest::Capture)
        else {
            panic!("missing boundary capture")
        };
        let pending = r.session.recent_request(RecentRequest::Capture);
        assert_eq!(
            r.session
                .recent_request(RecentRequest::CaptureMarkerRead { id: id.clone() }),
            RecentReply::None
        );
        assert_eq!(r.session.recent_request(RecentRequest::Capture), pending);
        let before = r.doc.text.clone();
        assert!(matches!(
            r.session
                .recent_request(RecentRequest::CaptureRetireMarker {
                    id,
                    observation: CaptureObservation {
                        range: range(0, 3),
                        text: "한글 ".into(),
                        selected: range(3, 0),
                        marked: None,
                    },
                }),
            RecentReply::Rejected { .. }
        ));
        assert_eq!(r.doc.text, before);
        assert!(!r.session.has_flip_window());
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
    }
}

#[test]
fn marker_retirement_failed_evidence_retires_authority_and_cannot_resurrect_adjacent_echo() {
    for failure in [
        "incomplete",
        "word",
        "boundary",
        "prefix",
        "suffix",
        "range",
        "length",
        "negative",
        "overflow",
        "caret",
        "left",
        "selection",
        "mark",
        "empty_mark",
    ] {
        let mut r = Rig::new();
        let (id, _) = pending_marker_capture(&mut r, "\u{feff}", true);
        let exact = retire_marker_observation(&mut r);
        let mut observation = exact.clone();
        match failure {
            "incomplete" => {
                observation.text = "한글".into();
                observation.range.length = 2;
                observation.selected = range(2, 0);
            }
            "word" => observation.text = "한굴 ".into(),
            "boundary" => observation.text = "한글!".into(),
            "prefix" => observation.text = "\u{feff}한글 ".into(),
            "suffix" => observation.text = "한글 x".into(),
            "range" => observation.range.location = 1,
            "length" => observation.range.length = 4,
            "negative" => observation.range.location = -1,
            "overflow" => observation.range.location = i64::MAX,
            "caret" => observation.selected = range(4, 0),
            "left" => observation.selected = range(2, 0),
            "selection" => observation.selected = range(2, 1),
            "mark" => observation.marked = Some(range(0, 2)),
            "empty_mark" => observation.marked = Some(range(3, 0)),
            _ => unreachable!(),
        }
        let before = r.doc.text.clone();
        assert!(
            matches!(
                r.session
                    .recent_request(RecentRequest::CaptureRetireMarker {
                        id: id.clone(),
                        observation,
                    }),
                RecentReply::Rejected { .. }
            ),
            "{failure}"
        );
        assert_eq!(r.doc.text, before, "{failure}");
        assert!(!r.session.has_flip_window(), "{failure}");
        assert_eq!(
            r.session.recent_request(RecentRequest::Capture),
            RecentReply::None
        );
        assert!(matches!(
            r.session
                .recent_request(RecentRequest::CaptureRetireMarker {
                    id,
                    observation: exact,
                }),
            RecentReply::Rejected { .. }
        ));
        // Restore the old location/text/caret echo exactly: failed evidence must not
        // leave the immediate window able to replace this now-unowned occurrence.
        r.doc.replace(range(0, 0), "\u{feff}", false);
        r.doc.selected = range(4, 0);
        let echoed = r.doc.text.clone();
        assert!(!r.session.handle(Key::Cycle, &mut r.doc), "{failure}");
        assert_eq!(r.doc.text, echoed, "{failure}");
        assert_eq!(r.doc.selected, range(4, 0));
        assert_eq!(
            r.session.recent_request(RecentRequest::LocalRead {
                selected: r.doc.selected,
            }),
            RecentReply::None
        );
        assert!(r.engine.pending().is_empty(), "{failure}");
        assert!(r.engine.learned().is_empty(), "{failure}");
    }
}

#[test]
fn stale_and_replayed_marker_ids_preserve_a_newer_valid_marker_capture() {
    let mut r = Rig::new();
    let (old_id, _) = pending_marker_capture(&mut r, "\u{feff}", true);
    let old_observation = retire_marker_observation(&mut r);
    assert_eq!(
        r.session
            .recent_request(RecentRequest::CaptureRetireMarker {
                id: old_id.clone(),
                observation: old_observation.clone(),
            }),
        RecentReply::Accepted
    );
    r.session.recent_request(RecentRequest::Invalidate);
    r.doc.replace(range(0, 3), "", false);
    let (id, _) = pending_marker_capture(&mut r, "\u{feff}", true);
    assert_ne!(id, old_id);
    let exact = retire_marker_observation(&mut r);
    let newer = r.session.recent_request(RecentRequest::Capture);
    for stale in [old_id, "999999".into(), "0".into(), format!("0{id}")] {
        assert_eq!(
            r.session
                .recent_request(RecentRequest::CaptureMarkerRead { id: stale.clone() }),
            RecentReply::None
        );
        assert_eq!(r.session.recent_request(RecentRequest::Capture), newer);
        assert!(matches!(
            r.session
                .recent_request(RecentRequest::CaptureRetireMarker {
                    id: stale,
                    observation: old_observation.clone(),
                }),
            RecentReply::Rejected { .. }
        ));
        assert_eq!(r.session.recent_request(RecentRequest::Capture), newer);
        assert!(r.session.has_flip_window());
        assert_eq!(r.doc.text, "한글 ");
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
    }
    assert_eq!(
        r.session
            .recent_request(RecentRequest::CaptureRetireMarker {
                id,
                observation: exact,
            }),
        RecentReply::Accepted
    );
    local_cycle(&mut r);
    assert_eq!(r.doc.text, "gksrmf ");
}

#[test]
fn marker_read_is_disabled_or_read_only_even_during_native_delete_transactions() {
    let mut disabled = Rig::new();
    disabled
        .session
        .recent_request(RecentRequest::Enable { enabled: false });
    assert_eq!(
        disabled
            .session
            .recent_request(RecentRequest::CaptureMarkerRead { id: "2".into() }),
        RecentReply::Disabled
    );
    assert!(disabled.engine.pending().is_empty());
    for delimiter in [false, true] {
        let mut r = Rig::new();
        r.doc.insert_text("\u{feff}", None);
        r.word("gksrmf");
        let id = if delimiter {
            delimiter_ticket(&mut r, 0).0
        } else {
            let RecentReply::DeleteReady { id } =
                r.session.recent_request(RecentRequest::DeletePrepare {
                    snapshot: r.doc.snapshot(),
                })
            else {
                panic!("missing delete receipt")
            };
            id
        };
        assert_eq!(
            r.session
                .recent_request(RecentRequest::CaptureMarkerRead { id: id.clone() }),
            RecentReply::None
        );
        assert!(r.session.recent_busy());
        assert_eq!(r.doc.text, "\u{feff}한글 ");
        r.doc.replace(range(3, 1), "", false);
        let reply = if delimiter {
            r.session.recent_request(RecentRequest::DelimiterAck {
                id,
                observation: Some(r.doc.observe(range(0, 3))),
            })
        } else {
            r.session.recent_request(RecentRequest::DeleteAck {
                id,
                snapshot: Some(r.doc.snapshot()),
            })
        };
        assert_eq!(reply, RecentReply::Accepted);
        assert!(!r.session.recent_busy());
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
    }
}

#[test]
fn marker_retirement_refuses_a_flipped_capture_without_learning() {
    let mut r = Rig::new();
    pending_marker_capture(&mut r, "\u{feff}", true);
    r.capture(CaptureStage::Boundary);
    assert!(r.session.handle(Key::Cycle, &mut r.doc));
    assert_eq!(r.doc.text, "\u{feff}gksrmf ");
    let RecentReply::Capture { id, .. } = r.session.recent_request(RecentRequest::Capture) else {
        panic!("missing flipped capture")
    };
    let pending = r.session.recent_request(RecentRequest::Capture);
    assert_eq!(
        r.session
            .recent_request(RecentRequest::CaptureMarkerRead { id: id.clone() }),
        RecentReply::None
    );
    assert_eq!(r.session.recent_request(RecentRequest::Capture), pending);
    assert!(matches!(
        r.session
            .recent_request(RecentRequest::CaptureRetireMarker {
                id,
                observation: CaptureObservation {
                    range: range(0, 7),
                    text: "gksrmf ".into(),
                    selected: range(7, 0),
                    marked: None,
                },
            }),
        RecentReply::Rejected { .. }
    ));
    assert!(!r.session.has_flip_window());
    assert!(!r.session.handle(Key::Cycle, &mut r.doc));
    assert_eq!(r.doc.text, "\u{feff}gksrmf ");
    assert_eq!(
        r.session.recent_request(RecentRequest::IdleCommit),
        RecentReply::Accepted
    );
    assert!(r.engine.pending().is_empty());
    assert!(r.engine.learned().is_empty());
}

#[test]
fn marker_retirement_never_moves_an_older_entry_or_rebases_a_later_word() {
    let mut r = Rig::new();
    r.doc.insert_text("\u{feff}", None);
    r.word("gksrmf");
    for ch in "gksrmf".chars() {
        assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
    }
    assert!(!r.session.handle(Key::Printable(' '), &mut r.doc));
    r.capture(CaptureStage::Word);
    r.doc.insert_text(" ", None);
    let RecentReply::Capture { id, .. } = r.session.recent_request(RecentRequest::Capture) else {
        panic!("missing later capture")
    };
    assert_eq!(
        r.session
            .recent_request(RecentRequest::CaptureMarkerRead { id: id.clone() }),
        RecentReply::None
    );
    assert!(matches!(
        r.session
            .recent_request(RecentRequest::CaptureRetireMarker {
                id,
                observation: CaptureObservation {
                    range: range(0, 3),
                    text: "한글 ".into(),
                    selected: range(3, 0),
                    marked: None,
                },
            }),
        RecentReply::Rejected { .. }
    ));
    assert_eq!(r.doc.text, "\u{feff}한글 한글 ");
    assert!(!r.session.has_flip_window());
    assert_eq!(
        r.session.recent_request(RecentRequest::LocalRead {
            selected: r.doc.selected
        }),
        RecentReply::None
    );
    assert!(r.engine.pending().is_empty());
    assert!(r.engine.learned().is_empty());
    r.doc.selected = range(3, 0);
    assert_eq!(local_window(&mut r), range(0, 4));
    local_cycle(&mut r);
    assert_eq!(r.doc.text, "\u{feff}gksrmf 한글 ");
}

#[test]
fn stale_marker_request_cannot_cancel_a_newer_delete_or_delimiter_transaction() {
    for delimiter in [false, true] {
        let mut r = Rig::new();
        r.doc.insert_text("\u{feff}", None);
        r.word("gksrmf");
        let id = if delimiter {
            delimiter_ticket(&mut r, 0).0
        } else {
            let RecentReply::DeleteReady { id } =
                r.session.recent_request(RecentRequest::DeletePrepare {
                    snapshot: r.doc.snapshot(),
                })
            else {
                panic!("missing delete receipt")
            };
            id
        };
        let before = r.doc.text.clone();
        let had_flip = r.session.has_flip_window();
        assert!(matches!(
            r.session
                .recent_request(RecentRequest::CaptureRetireMarker {
                    id: "999999".into(),
                    observation: CaptureObservation {
                        range: range(0, 3),
                        text: "한글 ".into(),
                        selected: range(3, 0),
                        marked: None,
                    },
                }),
            RecentReply::Rejected { .. }
        ));
        assert!(
            r.session.recent_busy(),
            "the newer deletion receipt remains pending"
        );
        assert_eq!(r.session.has_flip_window(), had_flip);
        r.doc.replace(range(3, 1), "", false);
        let reply = if delimiter {
            r.session.recent_request(RecentRequest::DelimiterAck {
                id,
                observation: Some(r.doc.observe(range(0, 3))),
            })
        } else {
            r.session.recent_request(RecentRequest::DeleteAck {
                id,
                snapshot: Some(r.doc.snapshot()),
            })
        };
        assert_eq!(reply, RecentReply::Accepted);
        assert!(!r.session.recent_busy());
        assert_eq!(before, "\u{feff}한글 ");
        assert_eq!(r.doc.text, "\u{feff}한글");
        assert!(!r.session.handle(Key::Cycle, &mut r.doc));
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
    }
}

#[test]
fn owned_segment_requires_verified_adjacent_delimiter_and_never_claims_a_boundary() {
    for pending_capture in [false, true] {
        for (suffix, right_units) in [("tail🚀", 0), ("tail🚀", 1), ("🚀tail", 2), ("", 0)] {
            let mut r = Rig::new();
            r.doc.insert_text("앞😀 ", None);
            if pending_capture {
                for ch in "gksrmf".chars() {
                    r.session.handle(Key::Letter(ch), &mut r.doc);
                }
                assert!(!r.session.handle(Key::Printable(' '), &mut r.doc));
                r.doc.insert_text(" ", None);
            } else {
                r.word("gksrmf");
            }
            // The suffix is real, but an unavailable optional read is not EOF.
            r.doc.text.push_str(suffix);
            let caret = r.doc.selected.location;
            let (id, after_window) = delimiter_ticket(&mut r, right_units);
            assert_eq!(
                r.session.recent_request(RecentRequest::CycleStatus),
                RecentReply::Accepted
            );
            r.doc.replace(range(caret - 1, 1), "", false); // Original host Backspace only.
            let receipt = r.doc.observe(after_window);
            assert_eq!(
                r.session.recent_request(RecentRequest::DelimiterAck {
                    id: id.clone(),
                    observation: Some(receipt.clone()),
                }),
                RecentReply::Accepted
            );
            assert!(matches!(
                r.session.recent_request(RecentRequest::DelimiterAck {
                    id,
                    observation: Some(receipt),
                }),
                RecentReply::Rejected { .. }
            ));
            assert_eq!(local_window(&mut r), after_window);
            assert_eq!(
                r.prepare(RecentAction::Cycle),
                RecentReply::None,
                "segment never authorizes marked whole-word reopening, even at actual EOF"
            );
            local_cycle(&mut r);
            assert_eq!(r.doc.text, format!("앞😀 gksrmf{suffix}"));
            assert_eq!(r.doc.marked, None);
            let learned = r.engine.pending();
            assert_eq!(learned.get("gksrmf"), Some(&Language::English));
            for _ in 0..6 {
                local_cycle(&mut r);
                assert_eq!(r.engine.pending(), learned);
            }
        }
    }
}

#[test]
fn delimiter_preflight_refuses_selection_changed_prefix_word_and_unowned_occurrences() {
    for failure in [
        "prefix",
        "word",
        "space",
        "selection",
        "caret",
        "mark",
        "extent",
        "right",
    ] {
        let mut r = Rig::new();
        r.doc.insert_text("😀 ", None);
        r.word("gksrmf");
        r.doc.text.push('x');
        let window = local_window(&mut r);
        let mut observation = r.doc.observe(window);
        let mut right = None;
        match failure {
            "prefix" => observation.text = format!("!{}", &observation.text[1..]),
            "word" => observation.text = " 한굴 ".into(),
            "space" => observation.text = " 한글!".into(),
            "selection" => observation.selected.length = 1,
            "caret" => observation.selected.location -= 1,
            "mark" => observation.marked = Some(range(3, 2)),
            "extent" => observation.range.length -= 1,
            "right" => {
                let mut o = r.doc.observe(range(window.location, window.length + 1));
                o.text = " 한굴 x".into();
                right = Some(o);
            }
            _ => unreachable!(),
        }
        assert!(
            matches!(
                r.session
                    .recent_request(RecentRequest::DelimiterPrepare { observation, right }),
                RecentReply::Rejected { .. }
            ),
            "{failure}"
        );
        assert_eq!(
            r.session.recent_request(RecentRequest::LocalRead {
                selected: r.doc.selected
            }),
            RecentReply::None
        );
        assert!(
            !r.session.has_flip_window(),
            "refused delimiter attempt: {failure}"
        );
        let old_text = r.doc.text.clone();
        let old_caret = r.doc.selected;
        assert!(
            !r.session.handle(Key::Cycle, &mut r.doc),
            "old echo must not revive {failure}"
        );
        assert_eq!(r.doc.text, old_text);
        assert_eq!(r.doc.selected, old_caret);
        assert!(r.engine.pending().is_empty());
    }
    let mut cancelled = Rig::new();
    cancelled.word("gksrmf");
    assert!(cancelled.session.has_flip_window());
    assert_eq!(
        cancelled
            .session
            .recent_request(RecentRequest::DelimiterCancel),
        RecentReply::Accepted
    );
    assert!(!cancelled.session.has_flip_window());
    assert!(!cancelled.session.handle(Key::Cycle, &mut cancelled.doc));
    assert_eq!(cancelled.doc.text, "한글 ");
    assert!(cancelled.engine.pending().is_empty());

    let mut r = Rig::new();
    r.word("gksrmf");
    r.session.handle(Key::Right, &mut r.doc); // Adjacent commit retired, even if caret echoes match.
    assert_eq!(
        r.session.recent_request(RecentRequest::DelimiterRead {
            selected: r.doc.selected
        }),
        RecentReply::None
    );
    // Full-extent deletion may produce empty boundary history; it gets no local exemption.
    owned_backspace(&mut r, 1);
    assert_eq!(
        r.session.recent_request(RecentRequest::LocalRead {
            selected: r.doc.selected
        }),
        RecentReply::None
    );
}

#[test]
fn delimiter_postflight_refuses_ambiguous_edits_and_cannot_resurrect_a_retired_segment() {
    for failure in [
        "prefix",
        "word",
        "right",
        "caret",
        "selection",
        "mark",
        "null",
        "invalidate",
        "second delete",
    ] {
        let mut r = Rig::new();
        r.doc.insert_text("😀 ", None);
        r.word("gksrmf");
        r.doc.text.push_str("tail");
        let caret = r.doc.selected.location;
        let (id, window) = delimiter_ticket(&mut r, 1);
        r.doc.replace(range(caret - 1, 1), "", false);
        let mut observation = r.doc.observe(window);
        match failure {
            "prefix" => observation.text = "!한글t".into(),
            "word" => observation.text = " 한굴t".into(),
            "right" => observation.text = " 한글x".into(),
            "caret" => observation.selected.location += 1,
            "selection" => observation.selected.length = 1,
            "mark" => observation.marked = Some(range(3, 2)),
            "invalidate" => {
                r.session.recent_request(RecentRequest::Invalidate);
            }
            "second delete" => {
                // A distinct deletion request retires the immutable delimiter proposal.
                r.session.recent_request(RecentRequest::DeletePrepare {
                    snapshot: r.doc.snapshot(),
                });
            }
            _ => {}
        }
        assert!(
            matches!(
                r.session.recent_request(RecentRequest::DelimiterAck {
                    id: id.clone(),
                    observation: (failure != "null").then_some(observation),
                }),
                RecentReply::Rejected { .. }
            ),
            "{failure}"
        );
        assert!(matches!(
            r.session.recent_request(RecentRequest::DelimiterAck {
                id,
                observation: Some(r.doc.observe(window)),
            }),
            RecentReply::Rejected { .. }
        ));
        assert_eq!(
            r.session.recent_request(RecentRequest::LocalRead {
                selected: r.doc.selected
            }),
            RecentReply::None
        );
        assert!(r.engine.pending().is_empty());
    }
}

#[test]
fn cycle_status_is_policy_only_and_does_not_consume_any_receipt() {
    let mut r = Rig::new();
    r.session
        .recent_request(RecentRequest::Enable { enabled: false });
    assert_eq!(
        r.session.recent_request(RecentRequest::CycleStatus),
        RecentReply::Accepted,
        "no document access still reserves current-composition and idle commands"
    );
    r.session.toggle_pause(&mut r.doc);
    assert_eq!(
        r.session.recent_request(RecentRequest::CycleStatus),
        RecentReply::Disabled
    );
    r.session.toggle_pause(&mut r.doc);
    r.session
        .recent_request(RecentRequest::Enable { enabled: true });
    r.word("gksrmf");
    let (id, window) = delimiter_ticket(&mut r, 0);
    for _ in 0..3 {
        assert_eq!(
            r.session.recent_request(RecentRequest::CycleStatus),
            RecentReply::Accepted
        );
    }
    let caret = r.doc.selected.location;
    r.doc.replace(range(caret - 1, 1), "", false);
    assert_eq!(
        r.session.recent_request(RecentRequest::DelimiterAck {
            id,
            observation: Some(r.doc.observe(window)),
        }),
        RecentReply::Accepted
    );
    let policies = AppPolicies::new([(
        "disabled".into(),
        tacit_core::store::policy::Override {
            enabled: Some(false),
            ..Default::default()
        },
    )]);
    r.session = InputSession::new(r.engine.clone(), policies, true);
    r.session.activate(Some("disabled"));
    assert_eq!(
        r.session.recent_request(RecentRequest::CycleStatus),
        RecentReply::Disabled
    );
}

fn range_with_boundary(r: RecentRange, boundary: &str, stage: CaptureStage) -> RecentRange {
    range(
        r.location,
        r.length
            + if stage == CaptureStage::Boundary {
                boundary.encode_utf16().count() as i64
            } else {
                0
            },
    )
}

fn owned_backspace(r: &mut Rig, units: i64) -> String {
    assert!(!r.session.handle(Key::Delete, &mut r.doc));
    let RecentReply::DeleteReady { id } = r.session.recent_request(RecentRequest::DeletePrepare {
        snapshot: r.doc.snapshot(),
    }) else {
        panic!("missing deletion receipt")
    };
    let caret = r.doc.selected.location;
    r.doc.replace(range(caret - units, units), "", false);
    assert_eq!(
        r.session.recent_request(RecentRequest::DeleteAck {
            id: id.clone(),
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Accepted
    );
    id
}

#[test]
fn repeated_boundary_deletes_preserve_owned_word_and_earlier_entry() {
    for extra in [" ", "\n", "!", "\t"] {
        let mut r = Rig::new();
        r.doc.insert_text("😀 ", None);
        r.word("hello");
        r.word("dkssud");
        r.doc.insert_text(extra, None);
        r.doc.insert_text(" suffix", None);
        r.doc.selected.location -= 7;
        owned_backspace(&mut r, 1);
        owned_backspace(&mut r, 1);
        r.edit(RecentAction::Cycle);
        r.edit(RecentAction::Cancel);
        r.doc.selected = range(4, 0);
        r.edit(RecentAction::Cycle);
        r.edit(RecentAction::Cancel);
        assert!(r.engine.pending().is_empty());
    }
}

#[test]
fn unique_rendered_original_key_prefix_survives_word_suffix_delete() {
    let mut r = Rig::new();
    r.doc.insert_text("😀 ", None);
    r.word("hello");
    r.word("dkssud");
    owned_backspace(&mut r, 1);
    owned_backspace(&mut r, 1);
    assert_eq!(r.doc.text, "😀 hello 안");
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "😀 hello dks");
    r.edit(RecentAction::Cancel);
    assert!(r.engine.pending().is_empty());
    r.edit(RecentAction::Cycle);
    let receipt = r.edit(RecentAction::Confirm);
    assert_eq!(r.engine.pending().get("dks"), Some(&Language::English));
    assert!(!r.engine.pending().contains_key("dkssud"));
    assert!(matches!(
        r.session.recent_request(RecentRequest::Ack {
            id: receipt,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Rejected { .. }
    ));
    assert_eq!(r.engine.pending().get("dks"), Some(&Language::English));
    r.doc.selected = range(4, 0);
    r.edit(RecentAction::Cycle);
    r.edit(RecentAction::Cancel);
}

#[test]
fn shortened_prefix_keeps_original_case_through_reopening() {
    let mut r = Rig::new();
    r.word("Hello");
    owned_backspace(&mut r, 1);
    owned_backspace(&mut r, 1);
    assert_eq!(r.doc.text, "Hell");
    r.edit(RecentAction::Cycle);
    assert_ne!(r.doc.text, "Hell");
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "Hell");
    r.edit(RecentAction::Confirm);
    assert!(r.engine.pending().is_empty());
}

#[test]
fn corrected_then_shortened_prefix_uses_visible_learning_baseline() {
    let mut r = Rig::new();
    r.word("dkssud");
    r.doc.selected = range(2, 0);
    r.edit(RecentAction::Cycle);
    r.edit(RecentAction::Confirm);
    assert_eq!(r.doc.text, "dkssud ");
    assert_eq!(r.engine.pending().get("dkssud"), Some(&Language::English));
    owned_backspace(&mut r, 1);
    assert_eq!(
        r.engine.pending().get("dkssud"),
        Some(&Language::English),
        "delete must not settle a second whole-word correction"
    );
    assert_eq!(r.doc.text, "dkssu ");
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "안녀 ");
    let receipt = r.edit(RecentAction::Confirm);
    assert_eq!(r.engine.pending().get("dkssu"), Some(&Language::Korean));
    // This rig has no store path: each learn starts from the existing stateless
    // policy. The new correction belongs to the retained prefix, not the old keys.
    assert!(!r.engine.pending().contains_key("dkssud"));
    assert!(matches!(
        r.session.recent_request(RecentRequest::Ack {
            id: receipt,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Rejected { .. }
    ));
    assert_eq!(r.engine.pending().get("dkssu"), Some(&Language::Korean));
}

struct AmbiguousPrefix;
impl DecisionEngine for AmbiguousPrefix {
    fn decide(&self, keys: &str, _: &DecisionContext) -> Decision {
        Decision {
            language: Language::English,
            confidence: 1.0,
            output: self.render(keys, Language::English),
            explanation: String::new(),
            runner_up: None,
        }
    }
    fn render(&self, keys: &str, language: Language) -> String {
        if language == Language::English {
            if keys.len() < 3 {
                "a".into()
            } else {
                "ab".into()
            }
        } else {
            keys.into()
        }
    }
}

#[test]
fn ambiguous_prefix_drops_only_edited_occurrence() {
    let mut r = Rig::with_engine(Arc::new(LearningEngine::new(
        Box::new(AmbiguousPrefix),
        None,
    )));
    r.word("abc");
    r.word("abc");
    owned_backspace(&mut r, 1);
    owned_backspace(&mut r, 1);
    assert_eq!(r.prepare(RecentAction::Cycle), RecentReply::None);
    assert!(r.engine.pending().is_empty());
    r.doc.selected = range(1, 0);
    assert!(matches!(
        r.prepare(RecentAction::Cycle),
        RecentReply::Edit { .. }
    ));
}

#[test]
fn crlf_grapheme_boundary_delete_preserves_word() {
    let mut r = Rig::new();
    r.word("dkssud");
    r.doc.insert_text("\r\n", None);
    owned_backspace(&mut r, 2);
    owned_backspace(&mut r, 1);
    r.edit(RecentAction::Cycle);
    r.edit(RecentAction::Cancel);
}

#[test]
fn clipped_postflight_cannot_retain_origin_zero_word() {
    let mut r = Rig::new();
    r.word("dkssud");
    assert!(!r.session.handle(Key::Delete, &mut r.doc));
    let RecentReply::DeleteReady { id } = r.session.recent_request(RecentRequest::DeletePrepare {
        snapshot: r.doc.snapshot(),
    }) else {
        panic!("missing deletion receipt")
    };
    let caret = r.doc.selected.location;
    r.doc.replace(range(caret - 1, 1), "", false);
    let mut after = r.doc.snapshot();
    after.start = 1;
    after.text = "녕".into();
    assert!(matches!(
        r.session.recent_request(RecentRequest::DeleteAck {
            id,
            snapshot: Some(after),
        }),
        RecentReply::Rejected { .. }
    ));
}

#[test]
fn multi_scalar_non_grapheme_delete_is_rejected() {
    let mut r = Rig::new();
    r.word("dkssud");
    r.doc.insert_text(" ", None);
    assert!(!r.session.handle(Key::Delete, &mut r.doc));
    let RecentReply::DeleteReady { id } = r.session.recent_request(RecentRequest::DeletePrepare {
        snapshot: r.doc.snapshot(),
    }) else {
        panic!("missing deletion receipt")
    };
    let caret = r.doc.selected.location;
    r.doc.replace(range(caret - 2, 2), "", false);
    assert!(matches!(
        r.session.recent_request(RecentRequest::DeleteAck {
            id,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Rejected { .. }
    ));
    r.doc.selected = range(1, 0);
    assert_eq!(r.prepare(RecentAction::Cycle), RecentReply::None);
}

#[test]
fn stale_delete_ack_does_not_consume_pending_receipt() {
    let mut r = Rig::new();
    r.word("dkssud");
    assert!(!r.session.handle(Key::Delete, &mut r.doc));
    let RecentReply::DeleteReady { id } = r.session.recent_request(RecentRequest::DeletePrepare {
        snapshot: r.doc.snapshot(),
    }) else {
        panic!("missing deletion receipt")
    };
    assert!(matches!(
        r.session.recent_request(RecentRequest::DeleteAck {
            id: "999999".into(),
            snapshot: None,
        }),
        RecentReply::Rejected { .. }
    ));
    let caret = r.doc.selected.location;
    r.doc.replace(range(caret - 1, 1), "", false);
    assert_eq!(
        r.session.recent_request(RecentRequest::DeleteAck {
            id: id.clone(),
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Accepted
    );
    assert!(matches!(
        r.session.recent_request(RecentRequest::DeleteAck {
            id,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Rejected { .. }
    ));
}

#[test]
fn native_owned_space_delete_receipt_preserves_word_only_after_exact_postflight() {
    let mut r = Rig::new();
    r.doc.insert_text("앞😀 ", None);
    r.word("dkssud");
    assert!(!r.session.handle(Key::Delete, &mut r.doc));
    let RecentReply::DeleteReady { id } = r.session.recent_request(RecentRequest::DeletePrepare {
        snapshot: r.doc.snapshot(),
    }) else {
        panic!("missing deletion receipt")
    };
    let caret = r.doc.selected.location;
    r.doc.replace(range(caret - 1, 1), "", false);
    assert_eq!(
        r.session.recent_request(RecentRequest::DeleteAck {
            id,
            snapshot: Some(r.doc.snapshot())
        }),
        RecentReply::Accepted
    );
    r.edit(RecentAction::Cycle);
    r.edit(RecentAction::Confirm);
    assert_eq!(r.doc.text, "앞😀 dkssud");
}

#[test]
fn native_delete_receipt_rejects_unowned_and_changed_postflights_without_learning() {
    for mutation in 1..6 {
        let mut r = Rig::new();
        r.word("dkssud");
        assert!(!r.session.handle(Key::Delete, &mut r.doc));
        let reply = r.session.recent_request(RecentRequest::DeletePrepare {
            snapshot: r.doc.snapshot(),
        });
        {
            let RecentReply::DeleteReady { id } = reply else {
                panic!("missing receipt")
            };
            let caret = r.doc.selected.location;
            r.doc.replace(range(caret - 1, 1), "", false);
            let mut after = r.doc.snapshot();
            match mutation {
                1 => after.text.push('x'),
                2 => after.marked = Some(range(0, 1)),
                3 => after.selected.location -= 1,
                4 => after.document_length += 1,
                5 => after.text = "변경".into(),
                _ => unreachable!(),
            }
            assert!(matches!(
                r.session.recent_request(RecentRequest::DeleteAck {
                    id,
                    snapshot: Some(after)
                }),
                RecentReply::Rejected { .. }
            ));
        }
        r.doc.selected = range(1, 0);
        assert_eq!(r.prepare(RecentAction::Cycle), RecentReply::None);
        assert!(r.engine.pending().is_empty());
    }
}

#[test]
fn unacknowledged_word_boundary_delete_does_not_preserve_history() {
    let mut r = Rig::new();
    r.word("dkssud");
    let at = r.doc.selected.location;
    r.doc.replace(range(at - 1, 1), "", false);
    assert!(!r.session.handle(Key::Delete, &mut r.doc));
    assert!(matches!(
        r.session.recent_request(RecentRequest::DeletePrepare {
            snapshot: r.doc.snapshot()
        }),
        RecentReply::Rejected { .. }
    ));
    r.doc.selected = range(1, 0);
    assert_eq!(r.prepare(RecentAction::Cycle), RecentReply::None);
    assert!(r.engine.pending().is_empty());
}

#[test]
fn delete_preflight_rejects_selection_foreign_mark_and_partial_snapshot() {
    for mutation in 0..3 {
        let mut r = Rig::new();
        r.word("dkssud");
        assert!(!r.session.handle(Key::Delete, &mut r.doc));
        let mut before = r.doc.snapshot();
        match mutation {
            0 => before.selected.length = 1,
            1 => before.marked = Some(range(0, 1)),
            2 => {
                before.start = 1;
                before.text = "녕 ".into();
            }
            _ => unreachable!(),
        }
        assert!(matches!(
            r.session
                .recent_request(RecentRequest::DeletePrepare { snapshot: before }),
            RecentReply::Rejected { .. }
        ));
        r.doc.selected = range(1, 0);
        assert_eq!(r.prepare(RecentAction::Cycle), RecentReply::None);
        assert!(r.engine.pending().is_empty());
    }
}

#[test]
fn delete_receipt_rejects_merging_suffix_changed_context_and_replay() {
    for suffix in ["x", "!"] {
        let mut r = Rig::new();
        r.word("dkssud");
        let caret = r.doc.selected.location;
        r.doc.insert_text(suffix, None);
        r.doc.selected = range(caret, 0);
        assert!(!r.session.handle(Key::Delete, &mut r.doc));
        let RecentReply::DeleteReady { id } =
            r.session.recent_request(RecentRequest::DeletePrepare {
                snapshot: r.doc.snapshot(),
            })
        else {
            panic!("missing receipt")
        };
        r.doc.replace(range(caret - 1, 1), "", false);
        if suffix == "!" {
            r.doc.replace(range(caret - 1, 1), "?", false);
            r.doc.selected = range(caret - 1, 0);
        }
        assert!(matches!(
            r.session.recent_request(RecentRequest::DeleteAck {
                id: id.clone(),
                snapshot: Some(r.doc.snapshot())
            }),
            RecentReply::Rejected { .. }
        ));
        assert!(matches!(
            r.session.recent_request(RecentRequest::DeleteAck {
                id,
                snapshot: Some(r.doc.snapshot())
            }),
            RecentReply::Rejected { .. }
        ));
        r.doc.selected = range(1, 0);
        assert_eq!(r.prepare(RecentAction::Cycle), RecentReply::None);
        assert!(r.engine.pending().is_empty());
    }
}

#[test]
fn later_typing_navigation_and_word_only_mark_preserve_suffix_and_caret() {
    let mut r = Rig::new();
    r.doc.insert_text("앞😀 ", None);
    r.word("dkssud");
    r.word("hello");
    r.doc.selected = range(5, 0);
    r.edit(RecentAction::Open);
    assert_eq!(r.doc.text, "앞😀 dkssud hello ");
    assert_eq!(r.doc.marked, Some(range(4, 6)));
    assert_eq!(r.doc.selected, range(10, 0));
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "앞😀 안녕 hello ");
    assert_eq!(r.doc.marked, None);
    assert_eq!(r.doc.selected, range(6, 0));
    assert!(r.engine.pending().is_empty());
    // The later occurrence was translated, not rediscovered by equal text.
    r.doc.selected = range(8, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Confirm);
    assert_eq!(r.doc.text, "앞😀 안녕 ㅗ디ㅣㅐ ");
}

#[test]
fn equal_occurrences_have_distinct_ids_and_receipts_cannot_replay() {
    let mut r = Rig::new();
    let first = r.word("hello");
    let second = r.word("hello");
    assert_ne!(first, second);
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    let receipt = r.edit(RecentAction::Confirm);
    assert_eq!(r.engine.pending().get("hello"), Some(&Language::Korean));
    assert!(matches!(
        r.session.recent_request(RecentRequest::Ack {
            id: receipt,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Rejected { .. }
    ));
    assert!(r.engine.learned().is_empty());
    r.doc.selected = range(7, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Confirm);
    // In-memory LearningEngine intentionally reloads an empty store; persistence is tested below.
    assert_eq!(r.doc.text, "ㅗ디ㅣㅐ ㅗ디ㅣㅐ ");
}

#[test]
fn pending_edit_cannot_be_replaced_or_bypassed_and_wrong_id_keeps_it() {
    let mut r = Rig::new();
    r.word("hello");
    r.doc.selected = range(1, 0);
    let reply = r.prepare(RecentAction::Open);
    assert!(matches!(
        r.prepare(RecentAction::Open),
        RecentReply::Rejected { .. }
    ));
    let text = r.doc.text.clone();
    assert!(r.session.handle(Key::Letter('a'), &mut r.doc));
    r.session.commit(&mut r.doc);
    assert_eq!(r.doc.text, text);
    assert!(matches!(
        r.session.recent_request(RecentRequest::Ack {
            id: "99999".into(),
            snapshot: None,
        }),
        RecentReply::Rejected { .. }
    ));
    let id = r.doc.apply(reply);
    assert_eq!(
        r.session.recent_request(RecentRequest::Ack {
            id,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Accepted
    );
}

#[test]
fn failed_ack_discards_without_learning_or_compensating_edit() {
    for mutate in [false, true] {
        let mut r = Rig::new();
        r.word("hello");
        r.doc.selected = range(1, 0);
        r.edit(RecentAction::Open);
        let reply = r.prepare(RecentAction::Confirm);
        let RecentReply::Edit { ref id, .. } = reply else {
            panic!()
        };
        let id = id.clone();
        if mutate {
            r.doc.apply(reply);
        }
        assert!(matches!(
            r.session
                .recent_request(RecentRequest::Ack { id, snapshot: None }),
            RecentReply::Rejected { .. }
        ));
        assert!(r.engine.pending().is_empty());
        assert!(
            !r.session.recent_busy(),
            "failure must retire pending and open ownership"
        );
        let text = r.doc.text.clone();
        let marked = r.doc.marked;
        assert!(matches!(r.prepare(RecentAction::Open), RecentReply::None));
        assert_eq!(
            r.doc.text, text,
            "a failed receipt must not compensate or retry"
        );
        assert_eq!(
            r.doc.marked, marked,
            "core must not clear an unverified native mark"
        );
    }
}

#[test]
fn edge_carets_selection_foreign_marks_context_and_overflow_refuse() {
    let mut r = Rig::new();
    r.word("hello");
    for selected in [range(0, 0), range(6, 0), range(1, 1)] {
        r.doc.selected = selected;
        assert!(!matches!(
            r.prepare(RecentAction::Open),
            RecentReply::Edit { .. }
        ));
    }
    r.doc.selected = range(1, 0);
    r.doc.marked = Some(range(0, 5));
    assert!(!matches!(
        r.prepare(RecentAction::Open),
        RecentReply::Edit { .. }
    ));
    r.doc.marked = None;
    let mut snapshot = r.doc.snapshot();
    snapshot.start = i64::MAX;
    assert!(matches!(
        r.session.recent_request(RecentRequest::Prepare {
            action: RecentAction::Open,
            snapshot,
        }),
        RecentReply::Rejected { .. }
    ));
    r.doc.replace(range(5, 1), "x", false);
    r.doc.selected = range(1, 0);
    assert!(!matches!(
        r.prepare(RecentAction::Open),
        RecentReply::Edit { .. }
    ));
}

#[test]
fn word_end_opens_owned_korean_word_and_preserves_suffix_through_cycles() {
    let mut r = Rig::new();
    r.word("dkssud");
    r.word("hello");
    assert_eq!(r.doc.text, "안녕 hello ");
    r.doc.selected = range(2, 0);

    let proposal = r.prepare(RecentAction::Open);
    assert!(matches!(
        &proposal,
        RecentReply::Edit { action: RecentEditAction::Mark, range: target, text, caret: 6, .. }
            if *target == range(0, 2) && text == "dkssud"
    ));
    let id = r.doc.apply(proposal);
    assert_eq!(r.doc.text, "dkssud hello ");
    assert_eq!(r.doc.marked, Some(range(0, 6)));
    assert_eq!(r.doc.selected, range(6, 0));
    assert_eq!(
        r.session.recent_request(RecentRequest::Ack {
            id: id.clone(),
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Accepted
    );
    assert!(matches!(
        r.session.recent_request(RecentRequest::Ack {
            id,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Rejected { .. }
    ));
    assert!(r.engine.pending().is_empty());
    assert!(r.engine.learned().is_empty());

    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "안녕 hello ");
    assert_eq!(r.doc.marked, Some(range(0, 2)));
    assert_eq!(r.doc.selected, range(2, 0));
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "안녕 hello ");
    assert_eq!(r.doc.marked, None);
    assert_eq!(r.doc.selected, range(2, 0));
    assert!(r.engine.pending().is_empty());
    assert!(r.engine.learned().is_empty());

    r.edit(RecentAction::Open);
    let receipt = r.edit(RecentAction::Confirm);
    assert_eq!(r.doc.text, "dkssud hello ");
    assert_eq!(r.doc.selected, range(6, 0));
    assert_eq!(r.doc.marked, None);
    assert_eq!(r.engine.pending().get("dkssud"), Some(&Language::English));
    assert!(matches!(
        r.session.recent_request(RecentRequest::Ack {
            id: receipt,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Rejected { .. }
    ));
    assert!(r.engine.learned().is_empty());
    r.edit(RecentAction::Open);
    assert_eq!(r.doc.text, "안녕 hello ");
    assert_eq!(r.doc.marked, Some(range(0, 2)));
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "dkssud hello ");
    assert_eq!(r.doc.selected, range(6, 0));
    assert_eq!(r.engine.pending().get("dkssud"), Some(&Language::English));
    assert!(r.engine.learned().is_empty());
}

#[test]
fn word_end_supports_single_letter_and_direct_commit_at_document_end() {
    let mut r = Rig::new();
    r.word("a");
    r.doc.selected = range(1, 0);
    let proposal = r.prepare(RecentAction::Open);
    assert!(matches!(
        &proposal,
        RecentReply::Edit { action: RecentEditAction::Mark, range: target, text, caret: 1, .. }
            if *target == range(0, 1) && text == "ㅁ"
    ));
    let id = r.doc.apply(proposal);
    assert_eq!(r.doc.text, "ㅁ ");
    assert_eq!(r.doc.marked, Some(range(0, 1)));
    assert_eq!(
        r.session.recent_request(RecentRequest::Ack {
            id,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Accepted
    );
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "a ");

    let mut r = Rig::new();
    for ch in "dkssud".chars() {
        assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
    }
    r.session.commit(&mut r.doc);
    r.capture(CaptureStage::Word);
    assert_eq!(r.doc.text, "안녕");
    assert_eq!(r.doc.selected, range(2, 0));
    let proposal = r.prepare(RecentAction::Open);
    assert!(matches!(
        &proposal,
        RecentReply::Edit { action: RecentEditAction::Mark, range: target, text, caret: 6, .. }
            if *target == range(0, 2) && text == "dkssud"
    ));
    let id = r.doc.apply(proposal);
    assert_eq!(r.doc.text, "dkssud");
    assert_eq!(r.doc.marked, Some(range(0, 6)));
    assert_eq!(
        r.session.recent_request(RecentRequest::Ack {
            id,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Accepted
    );
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "안녕");
    assert_eq!(r.doc.selected, range(2, 0));
}

#[test]
fn word_end_selects_the_owned_duplicate_occurrence_not_equal_text() {
    let mut r = Rig::new();
    let first = r.word("hello");
    let second = r.word("hello");
    assert_ne!(first, second);
    r.doc.selected = range(11, 0);
    let proposal = r.prepare(RecentAction::Open);
    assert!(matches!(
        &proposal,
        RecentReply::Edit { action: RecentEditAction::Mark, range: target, text, caret: 10, .. }
            if *target == range(6, 5) && text == "ㅗ디ㅣㅐ"
    ));
    let id = r.doc.apply(proposal);
    assert_eq!(r.doc.text, "hello ㅗ디ㅣㅐ ");
    assert_eq!(r.doc.marked, Some(range(6, 4)));
    assert_eq!(r.doc.selected, range(10, 0));
    assert_eq!(
        r.session.recent_request(RecentRequest::Ack {
            id,
            snapshot: Some(r.doc.snapshot()),
        }),
        RecentReply::Accepted
    );
    r.edit(RecentAction::Cancel);
    r.doc.selected = range(5, 0);
    r.edit(RecentAction::Open);
    assert_eq!(r.doc.text, "ㅗ디ㅣㅐ hello ");
    assert_eq!(r.doc.marked, Some(range(0, 4)));
    assert_eq!(r.doc.selected, range(4, 0));
    r.edit(RecentAction::Cancel);
}

#[test]
fn word_end_requires_boundary_receipt_to_open_newer_word() {
    let mut r = Rig::new();
    r.word("hello");
    for ch in "world".chars() {
        assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
    }
    assert!(!r.session.handle(Key::Printable(' '), &mut r.doc));
    r.capture(CaptureStage::Word);
    let RecentReply::Capture {
        id,
        range: word,
        boundary,
        stage,
        ..
    } = r.session.recent_request(RecentRequest::Capture)
    else {
        panic!("missing boundary capture")
    };
    assert_eq!(stage, CaptureStage::Boundary);
    r.doc.insert_text(" ", None);
    r.doc.selected = range(11, 0);
    assert_eq!(r.prepare(RecentAction::Open), RecentReply::None);
    let observation = r.doc.observe(range_with_boundary(word, &boundary, stage));
    assert_eq!(
        r.session.recent_request(RecentRequest::CaptureAck {
            id: id.clone(),
            stage,
            observation: Some(observation),
        }),
        RecentReply::Accepted
    );
    assert!(matches!(
        r.prepare(RecentAction::Open),
        RecentReply::Edit { .. }
    ));
    assert!(matches!(
        r.session.recent_request(RecentRequest::CaptureAck {
            id,
            stage,
            observation: None
        }),
        RecentReply::Rejected { .. }
    ));
    // Reset the rig instead of leaving the preceding unacknowledged edit pending.
    r = Rig::new();
    r.word("hello");
    r.word("world");
    r.doc.selected = range(5, 0);
    r.edit(RecentAction::Open);
    assert_eq!(r.doc.text, "ㅗ디ㅣㅐ world ");
    assert_eq!(r.doc.marked, Some(range(0, 4)));
    assert_eq!(r.doc.selected, range(4, 0));
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "hello world ");
    assert!(r.engine.pending().is_empty());
}

#[test]
fn delayed_boundary_accepts_only_witnessed_collapsed_positions() {
    for position in 6..=12 {
        let mut r = Rig::new();
        r.word("hello");
        for ch in "world".chars() {
            r.session.handle(Key::Letter(ch), &mut r.doc);
        }
        r.session.handle(Key::Printable(' '), &mut r.doc);
        r.capture(CaptureStage::Word);
        let RecentReply::Capture {
            id,
            range: word,
            boundary,
            stage,
            ..
        } = r.session.recent_request(RecentRequest::Capture)
        else {
            panic!()
        };
        r.doc.insert_text(" ", None);
        r.doc.selected = range(position, 0);
        let observation = r.doc.observe(range_with_boundary(word, &boundary, stage));
        assert_eq!(
            r.session.recent_request(RecentRequest::CaptureAck {
                id,
                stage,
                observation: Some(observation),
            }),
            RecentReply::Accepted,
            "position {position}"
        );
        if position > word.location && position <= word.location + word.length {
            assert!(matches!(
                r.prepare(RecentAction::Open),
                RecentReply::Edit { .. }
            ));
        } else {
            assert_eq!(r.prepare(RecentAction::Open), RecentReply::None);
        }
    }
}

#[test]
fn delayed_boundary_rejects_bad_observations_without_erasing_older_entry() {
    for case in 0..7 {
        let mut r = Rig::new();
        r.word("hello");
        for ch in "world".chars() {
            r.session.handle(Key::Letter(ch), &mut r.doc);
        }
        r.session.handle(Key::Printable(' '), &mut r.doc);
        r.capture(CaptureStage::Word);
        let RecentReply::Capture {
            id,
            range: word,
            boundary,
            stage,
            ..
        } = r.session.recent_request(RecentRequest::Capture)
        else {
            panic!()
        };
        r.doc.insert_text(" ", None);
        let mut observation = r.doc.observe(range_with_boundary(word, &boundary, stage));
        match case {
            0 => observation.selected = range(word.location - 1, 0),
            1 => observation.selected = range(word.location + word.length + 2, 0),
            2 => observation.selected = range(word.location, 1),
            3 => observation.marked = Some(range(word.location, 1)),
            4 => observation.text = "wOrld ".into(),
            5 => observation.text = "world!".into(),
            6 => observation.range = range(-1, 6),
            _ => unreachable!(),
        }
        assert!(
            matches!(
                r.session.recent_request(RecentRequest::CaptureAck {
                    id,
                    stage,
                    observation: Some(observation),
                }),
                RecentReply::Rejected { .. }
            ),
            "case {case}"
        );
        r.doc.selected = range(5, 0);
        assert!(
            matches!(r.prepare(RecentAction::Open), RecentReply::Edit { .. }),
            "case {case}"
        );
    }
}

#[test]
fn word_and_flipped_boundary_receipts_still_require_exact_end() {
    let mut r = Rig::new();
    for ch in "hello".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.handle(Key::Printable(' '), &mut r.doc);
    let RecentReply::Capture {
        id,
        range: word,
        stage,
        ..
    } = r.session.recent_request(RecentRequest::Capture)
    else {
        panic!()
    };
    let mut observation = r.doc.observe(word);
    observation.selected = range(word.location + 1, 0);
    assert!(matches!(
        r.session.recent_request(RecentRequest::CaptureAck {
            id,
            stage,
            observation: Some(observation),
        }),
        RecentReply::Rejected { .. }
    ));

    let mut r = Rig::new();
    r.word("hello");
    assert!(r.session.handle(Key::Cycle, &mut r.doc));
    let RecentReply::Capture {
        id,
        range: word,
        boundary,
        stage,
        ..
    } = r.session.recent_request(RecentRequest::Capture)
    else {
        panic!()
    };
    let mut observation = r.doc.observe(range_with_boundary(word, &boundary, stage));
    observation.selected = range(word.location + 1, 0);
    assert!(matches!(
        r.session.recent_request(RecentRequest::CaptureAck {
            id,
            stage,
            observation: Some(observation),
        }),
        RecentReply::Rejected { .. }
    ));
}

struct AstralWord;
impl DecisionEngine for AstralWord {
    fn decide(&self, _keys: &str, _context: &DecisionContext) -> Decision {
        Decision {
            language: Language::English,
            confidence: 1.0,
            output: "𐐀".into(),
            explanation: String::new(),
            runner_up: None,
        }
    }
    fn render(&self, keys: &str, language: Language) -> String {
        if language == Language::English {
            "𐐀".into()
        } else {
            keys.into()
        }
    }
}

#[test]
fn delayed_boundary_rejects_utf16_scalar_split() {
    let mut r = Rig::with_engine(Arc::new(LearningEngine::new(Box::new(AstralWord), None)));
    for ch in "hello".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.handle(Key::Printable(' '), &mut r.doc);
    r.capture(CaptureStage::Word);
    let RecentReply::Capture {
        id,
        range: word,
        boundary,
        stage,
        ..
    } = r.session.recent_request(RecentRequest::Capture)
    else {
        panic!()
    };
    assert_eq!(word.length, 2);
    r.doc.insert_text(" ", None);
    let mut observation = r.doc.observe(range_with_boundary(word, &boundary, stage));
    observation.selected = range(word.location + 1, 0);
    assert!(matches!(
        r.session.recent_request(RecentRequest::CaptureAck {
            id,
            stage,
            observation: Some(observation),
        }),
        RecentReply::Rejected { .. }
    ));
}

#[test]
fn changed_outside_context_or_wrong_mark_rejects_postflight() {
    for wrong_mark in [false, true] {
        let mut r = Rig::new();
        r.word("hello");
        r.word("world");
        r.doc.selected = range(1, 0);
        let reply = r.prepare(RecentAction::Open);
        let id = r.doc.apply(reply);
        let mut snapshot = r.doc.snapshot();
        if wrong_mark {
            snapshot.marked = Some(range(1, 5));
        } else {
            snapshot.text = snapshot.text.replace("world", "World");
        }
        assert!(matches!(
            r.session.recent_request(RecentRequest::Ack {
                id,
                snapshot: Some(snapshot),
            }),
            RecentReply::Rejected { .. }
        ));
        assert!(r.engine.pending().is_empty());
    }
}

#[cfg(feature = "japanese")]
#[test]
fn japanese_enabled_session_keeps_korean_historical_alternative_for_english() {
    let engine = Arc::new(
        LearningEngine::new(
            Box::new(SplittingEngine::new(
                Box::new(HeuristicEngine::new()),
                EnglishModel::shared(),
            )),
            None,
        )
        .with_languages(tacit_core::Languages::legacy(true)),
    );
    assert!(engine.languages().contains(Language::Japanese));
    let mut r = Rig::with_engine(engine);
    r.word("hello");
    assert_eq!(r.doc.text, "hello ");
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "ㅗ디ㅣㅐ ");
    assert_eq!(r.doc.marked, Some(range(0, 4)));
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "hello ");
    r.edit(RecentAction::Confirm);
    assert!(r.engine.pending().is_empty());
}

#[test]
fn original_ascii_case_survives_reopening() {
    let mut r = Rig::new();
    r.word("Hello");
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "Hello ");
    r.edit(RecentAction::Confirm);
    assert!(r.engine.pending().is_empty());
}

#[test]
fn word_and_boundary_receipts_are_separate_and_replay_is_refused() {
    let mut r = Rig::new();
    for ch in "hello".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.handle(Key::Printable(' '), &mut r.doc);
    let RecentReply::Capture { id, .. } = r.session.recent_request(RecentRequest::Capture) else {
        panic!()
    };
    let occurrence = r.capture(CaptureStage::Word);
    let observation = r.doc.observe(range(0, 5));
    assert!(matches!(
        r.session.recent_request(RecentRequest::CaptureAck {
            id: id.clone(),
            stage: CaptureStage::Word,
            observation: Some(observation),
        }),
        RecentReply::Rejected { .. }
    ));
    // A repeated word receipt cannot discard the boundary stage.
    r.doc.insert_text(" ", None);
    assert_eq!(r.capture(CaptureStage::Boundary), occurrence);
    assert!(matches!(
        r.session.recent_request(RecentRequest::Capture),
        RecentReply::None
    ));
}

#[test]
fn direct_commit_captures_but_unknown_left_origin_and_merging_starts_do_not() {
    let mut r = Rig::new();
    for ch in "hello".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.commit(&mut r.doc);
    r.capture(CaptureStage::Word);
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Cancel);
    let mut r = Rig::new();
    r.doc.insert_text("a", None);
    for ch in "hello".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.commit(&mut r.doc);
    assert!(matches!(
        r.session.recent_request(RecentRequest::Capture),
        RecentReply::None
    ));
    let mut r = Rig::new();
    let mut opaque = tacit_core::session::NoopClient;
    for ch in "hello".chars() {
        r.session.handle(Key::Letter(ch), &mut opaque);
    }
    r.session.commit(&mut opaque);
    assert!(matches!(
        r.session.recent_request(RecentRequest::Capture),
        RecentReply::None
    ));
    r.doc.insert_text("hello ", None);
    r.doc.selected = range(1, 0);
    assert_eq!(r.prepare(RecentAction::Open), RecentReply::None);
}

#[test]
fn twenty_entry_eviction_is_oldest_first_and_ids_are_not_reused() {
    let mut r = Rig::new();
    let mut ids = Vec::new();
    for _ in 0..21 {
        ids.push(r.word("hello"));
    }
    assert!(ids.windows(2).all(|x| x[0] != x[1]));
    r.doc.selected = range(1, 0);
    assert_eq!(r.prepare(RecentAction::Open), RecentReply::None);
    r.doc.selected = range(7, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Cancel);
}

#[test]
fn oversized_keys_and_snapshots_are_refused_without_affecting_typing() {
    let mut r = Rig::new();
    for ch in "a".repeat(257).chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.commit(&mut r.doc);
    assert_eq!(r.doc.text.encode_utf16().count(), 257);
    assert_eq!(
        r.session.recent_request(RecentRequest::Capture),
        RecentReply::None
    );
    let mut snapshot = r.doc.snapshot();
    snapshot.text = "a".repeat(4099);
    snapshot.document_length = 4099;
    assert!(matches!(
        r.session.recent_request(RecentRequest::Prepare {
            action: RecentAction::Open,
            snapshot,
        }),
        RecentReply::Rejected { .. }
    ));
}

#[test]
fn secure_discard_drops_ordinary_immediate_and_historical_state_without_finalization() {
    let mut r = Rig::new();
    r.word("hello");
    assert!(r.session.handle(Key::Cycle, &mut r.doc));
    r.session.discard();
    assert!(r.engine.pending().is_empty());
    assert!(!r.session.has_flip_window());
    assert!(!r.session.recent_busy());
    assert_eq!(
        r.session.recent_request(RecentRequest::Capture),
        RecentReply::None
    );
    r.session.handle(Key::Letter('a'), &mut r.doc);
    r.session.discard();
    assert!(!r.session.is_composing());
    let mut r = Rig::new();
    r.word("hello");
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    let text = r.doc.text.clone();
    r.session.discard();
    assert!(!r.session.recent_busy());
    assert_eq!(r.doc.text, text);
    assert!(r.engine.pending().is_empty());
}

#[test]
fn immediate_flip_updates_one_occurrence_after_receipt() {
    let mut r = Rig::new();
    let id = r.word("hello");
    assert!(r.session.handle(Key::Cycle, &mut r.doc));
    // Immediate flip replaces the word plus its already-present delimiter. Its receipt
    // validates both at once, at the actual native caret; the occurrence is not duplicated.
    assert_eq!(r.capture(CaptureStage::Boundary), id);
    r.session.handle(Key::Other, &mut r.doc);
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    assert_eq!(r.doc.text, "hello ");
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "ㅗ디ㅣㅐ ");
}

#[test]
fn opening_settles_prior_adjacent_correction_once_even_on_cancel_or_failed_ack() {
    for fail_open in [false, true] {
        let mut r = Rig::new();
        let occurrence = r.word("hello");
        assert!(r.session.handle(Key::Cycle, &mut r.doc));
        assert_eq!(r.capture(CaptureStage::Boundary), occurrence);
        assert!(r.engine.pending().is_empty());
        r.doc.selected = range(1, 0);
        let proposal = r.prepare(RecentAction::Open);
        let RecentReply::Edit { ref id, .. } = proposal else {
            panic!("expected historical opening");
        };
        let id = id.clone();
        // Closing the old adjacent window settles its already committed correction.
        assert_eq!(r.engine.pending().get("hello"), Some(&Language::Korean));
        if fail_open {
            assert!(matches!(
                r.session
                    .recent_request(RecentRequest::Ack { id, snapshot: None }),
                RecentReply::Rejected { .. }
            ));
        } else {
            r.doc.apply(proposal);
            assert_eq!(
                r.session.recent_request(RecentRequest::Ack {
                    id: id.clone(),
                    snapshot: Some(r.doc.snapshot()),
                }),
                RecentReply::Accepted
            );
            r.edit(RecentAction::Cancel);
            assert!(matches!(
                r.session.recent_request(RecentRequest::Ack {
                    id,
                    snapshot: Some(r.doc.snapshot()),
                }),
                RecentReply::Rejected { .. }
            ));
        }
        // Neither failed opening, cancel nor receipt replay promotes a second correction.
        assert_eq!(r.engine.pending().get("hello"), Some(&Language::Korean));
        assert!(r.engine.learned().is_empty());
        assert_eq!(r.doc.text, "ㅗ디ㅣㅐ ");
        assert!(!r.session.recent_busy());
    }
}

struct VisibleOriginEngine;
impl DecisionEngine for VisibleOriginEngine {
    fn decide(&self, keys: &str, context: &DecisionContext) -> Decision {
        Decision {
            language: if context.partial {
                Language::Korean
            } else {
                Language::English
            },
            confidence: 1.0,
            output: keys.into(),
            explanation: String::new(),
            runner_up: None,
        }
    }
}

#[test]
fn pinned_visible_origin_is_captured_and_historical_corrections_persist() {
    let root = std::env::temp_dir().join(format!("tacit-recent-pinned-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("lexicon.json");
    let _ = std::fs::remove_file(&path);
    let engine = Arc::new(LearningEngine::new(
        Box::new(VisibleOriginEngine),
        Some(path.clone()),
    ));
    assert_eq!(
        engine.decide("rr", &DecisionContext::default()).language,
        Language::English
    );
    let mut r = Rig::with_engine(engine);
    for _ in 0..2 {
        for ch in "rrr".chars() {
            assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
        }
        assert!(r.session.handle(Key::Delete, &mut r.doc));
        assert_eq!(r.session.keys(), "rr");
        assert_eq!(r.doc.read(r.doc.marked.unwrap()), "ㄱㄱ");
        assert!(!r.session.handle(Key::Printable(' '), &mut r.doc));
        let occurrence = r.capture(CaptureStage::Word);
        r.doc.insert_text(" ", None);
        assert_eq!(r.capture(CaptureStage::Boundary), occurrence);
        // Delete pins the visible Korean, but is not an explicit correction.
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
        assert!(!path.exists());
    }
    assert_eq!(r.doc.text, "ㄱㄱ ㄱㄱ ");
    for (index, caret) in [1, 4].into_iter().enumerate() {
        r.doc.selected = range(caret, 0);
        r.edit(RecentAction::Open);
        assert_eq!(r.doc.marked, Some(range(caret - 1, 2)));
        assert_eq!(r.doc.read(r.doc.marked.unwrap()), "rr");
        let before = r.engine.pending();
        let proposal = r.prepare(RecentAction::Confirm);
        assert_eq!(r.engine.pending(), before);
        let id = r.doc.apply(proposal);
        assert_eq!(
            r.engine.pending(),
            before,
            "native mutation alone cannot learn"
        );
        assert_eq!(
            r.session.recent_request(RecentRequest::Ack {
                id,
                snapshot: Some(r.doc.snapshot()),
            }),
            RecentReply::Accepted
        );
        if index == 0 {
            assert_eq!(r.engine.pending().get("rr"), Some(&Language::English));
            assert!(r.engine.learned().is_empty());
        } else {
            assert!(r.engine.pending().is_empty());
            assert_eq!(r.engine.learned().get("rr"), Some(&Language::English));
        }
        assert_eq!(r.doc.selected, range(caret + 1, 0));
        assert_eq!(r.doc.marked, None);
    }
    assert_eq!(r.doc.text, "rr rr ");
    let saved: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["learned"]["rr"], "english");
    assert_eq!(saved["once"], serde_json::json!({}));
    drop(r);
    // Reopen the exact saved file, without a setup helper deleting the evidence.
    let reopened = LearningEngine::new(Box::new(VisibleOriginEngine), Some(path.clone()));
    assert_eq!(reopened.learned().get("rr"), Some(&Language::English));
    assert!(reopened.pending().is_empty());
    assert_eq!(
        reopened
            .decide(
                "rr",
                &DecisionContext {
                    partial: true,
                    ..Default::default()
                }
            )
            .language,
        Language::English
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn edited_explicit_origin_is_not_resurrected_or_historically_captured() {
    for (initial, edits, keys) in [
        ("rr", vec![Key::Letter('r')], "rrr"),
        ("rrr", vec![Key::Delete], "rr"),
        ("rr", vec![Key::Delete, Key::Letter('r')], "rr"),
    ] {
        let mut r = Rig::with_engine(Arc::new(LearningEngine::new(
            Box::new(VisibleOriginEngine),
            None,
        )));
        for ch in initial.chars() {
            assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
        }
        assert_eq!(r.doc.text, "ㄱ".repeat(initial.len()));
        assert!(r.session.handle(Key::Cycle, &mut r.doc));
        assert_eq!(r.doc.text, initial);
        for key in edits {
            assert!(r.session.handle(key, &mut r.doc));
        }
        assert_eq!(r.session.keys(), keys);
        // Further unchanged cycles must not recapture the invalidated Korean origin.
        assert!(r.session.handle(Key::Cycle, &mut r.doc));
        assert_eq!(r.doc.text, "ㄱ".repeat(keys.len()));
        assert!(r.session.handle(Key::Cycle, &mut r.doc));
        assert_eq!(r.doc.text, keys);
        r.session.commit(&mut r.doc);
        assert_eq!(r.doc.text, keys);
        assert_eq!(r.doc.marked, None);
        assert_eq!(r.doc.selected, range(keys.len() as i64, 0));
        assert!(r.engine.pending().is_empty());
        assert!(r.engine.learned().is_empty());
        // Edited forced tokens deliberately have no trustworthy historical baseline.
        assert_eq!(
            r.session.recent_request(RecentRequest::Capture),
            RecentReply::None
        );
        r.doc.selected = range(1, 0);
        assert_eq!(r.prepare(RecentAction::Open), RecentReply::None);
        assert_eq!(r.prepare(RecentAction::Cycle), RecentReply::None);
        assert_eq!(r.doc.text, keys);
        assert_eq!(r.doc.marked, None);
        assert!(r.engine.pending().is_empty());
    }
}

#[test]
fn mixed_full_word_reconversion_preserves_delimiter_suffix_and_learning_settlement() {
    let root = std::env::temp_dir().join(format!("tacit-recent-mixed-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("lexicon.json");
    let _ = std::fs::remove_file(&path);
    // LearningEngine with no store deliberately reloads an empty stateless store on each
    // correction. Two-occurrence promotion therefore needs a real synthetic store.
    let mut r = Rig::with_engine(Arc::new(LearningEngine::new(
        Box::new(SplittingEngine::new(
            Box::new(HeuristicEngine::new()),
            EnglishModel::shared(),
        )),
        Some(path.clone()),
    )));
    assert_eq!(
        r.engine
            .decide("githubdp", &DecisionContext::default())
            .language,
        Language::Mixed
    );
    r.doc.insert_text("앞😀 ", None);
    r.word("githubdp");
    assert_eq!(r.doc.text, "앞😀 github에 ");
    r.word("githubdp");
    r.doc.insert_text("뒤😀", None);
    assert_eq!(r.doc.text, "앞😀 github에 github에 뒤😀");
    r.doc.selected = range(6, 0);
    r.edit(RecentAction::Open);
    assert_eq!(r.doc.text, "앞😀 githubdp github에 뒤😀");
    assert_eq!(r.doc.marked, Some(range(4, 8)));
    assert_eq!(r.doc.selected, range(12, 0));
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "앞😀 github에 github에 뒤😀");
    assert_eq!(r.doc.marked, Some(range(4, 7)));
    assert_eq!(r.doc.selected, range(11, 0));
    r.edit(RecentAction::Cycle);
    assert_eq!(r.doc.text, "앞😀 githubdp github에 뒤😀");
    assert_eq!(r.doc.marked, Some(range(4, 8)));
    r.edit(RecentAction::Cancel);
    assert_eq!(r.doc.text, "앞😀 github에 github에 뒤😀");
    assert_eq!(r.doc.selected, range(11, 0));
    assert_eq!(r.doc.marked, None);
    assert!(r.engine.pending().is_empty());
    assert!(r.engine.learned().is_empty());
    // Both English and Mixed are clean; the garbled all-Korean reading is pruned.
    for (index, origin) in [4, 13].into_iter().enumerate() {
        r.doc.selected = range(origin + 2, 0);
        r.edit(RecentAction::Open);
        assert_eq!(r.doc.marked, Some(range(origin, 8)));
        assert_eq!(r.doc.read(r.doc.marked.unwrap()), "githubdp");
        let before = r.engine.pending();
        let proposal = r.prepare(RecentAction::Confirm);
        let id = r.doc.apply(proposal);
        assert_eq!(r.engine.pending(), before);
        assert_eq!(
            r.session.recent_request(RecentRequest::Ack {
                id,
                snapshot: Some(r.doc.snapshot()),
            }),
            RecentReply::Accepted
        );
        assert_eq!(r.doc.selected, range(origin + 8, 0));
        assert_eq!(r.doc.marked, None);
        if index == 0 {
            assert_eq!(r.doc.text, "앞😀 githubdp github에 뒤😀");
            assert_eq!(r.engine.pending().get("githubdp"), Some(&Language::English));
            assert!(r.engine.learned().is_empty());
        } else {
            assert_eq!(r.doc.text, "앞😀 githubdp githubdp 뒤😀");
            assert!(
                r.engine.pending().is_empty(),
                "remaining evidence: {:?}",
                r.engine.pending()
            );
            assert_eq!(r.engine.learned().get("githubdp"), Some(&Language::English));
        }
    }
    let saved: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["learned"]["githubdp"], "english");
    assert_eq!(saved["once"], serde_json::json!({}));
    drop(r);
    let reopened = LearningEngine::new(
        Box::new(SplittingEngine::new(
            Box::new(HeuristicEngine::new()),
            EnglishModel::shared(),
        )),
        Some(path),
    );
    assert_eq!(reopened.learned().get("githubdp"), Some(&Language::English));
    std::fs::remove_dir_all(root).unwrap();
}

#[cfg(feature = "embedded-ja")]
#[test]
fn actual_japanese_commit_is_excluded_from_historical_capture_and_edits() {
    // Enabling a language on LearningEngine does not add a Japanese model to a default
    // EN/KO HeuristicEngine. Use the same trilingual engine constructor as production.
    let engine = tacit_core::make_engine(None, &tacit_core::Languages::legacy(true));
    assert!(engine.languages().contains(Language::Japanese));
    assert_eq!(
        engine
            .decide("konnichiha", &DecisionContext::default())
            .language,
        Language::Japanese
    );
    let mut r = Rig::with_engine(engine);
    r.doc.insert_text("앞😀 ", None);
    for ch in "konnichiha".chars() {
        assert!(r.session.handle(Key::Letter(ch), &mut r.doc));
    }
    assert_eq!(r.doc.text, "앞😀 こんにちは");
    assert_eq!(r.doc.marked, Some(range(4, 5)));
    r.session.commit(&mut r.doc);
    assert_eq!(r.doc.text, "앞😀 こんにちは");
    assert_eq!(r.doc.marked, None);
    assert_eq!(r.doc.selected, range(9, 0));
    assert!(!r.session.is_composing());
    assert_eq!(
        r.session.recent_request(RecentRequest::Capture),
        RecentReply::None
    );
    r.doc.insert_text(" 後😀", None);
    for action in [
        RecentAction::Open,
        RecentAction::Cycle,
        RecentAction::Cancel,
        RecentAction::Confirm,
    ] {
        r.doc.selected = range(6, 0);
        assert_eq!(r.prepare(action), RecentReply::None);
        assert_eq!(r.doc.text, "앞😀 こんにちは 後😀");
        assert_eq!(r.doc.selected, range(6, 0));
        assert_eq!(r.doc.marked, None);
    }
    assert!(r.engine.pending().is_empty());
    assert!(r.engine.learned().is_empty());
}

struct Diverging;
impl DecisionEngine for Diverging {
    fn decide(&self, keys: &str, context: &DecisionContext) -> Decision {
        let language = if context.partial {
            Language::English
        } else {
            Language::Korean
        };
        Decision {
            language,
            confidence: 1.0,
            output: keys.into(),
            explanation: String::new(),
            runner_up: None,
        }
    }
}

#[test]
fn acknowledged_independent_corrections_persist_and_reversal_keeps_shape_history() {
    let root = std::env::temp_dir().join(format!("tacit-recent-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("lexicon.json");
    let _ = std::fs::remove_file(&path);
    let engine = Arc::new(LearningEngine::new(Box::new(Diverging), Some(path.clone())));
    let mut r = Rig::with_engine(engine);
    r.word("dkssud");
    r.word("dkssud");
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Cancel);
    assert!(!path.exists(), "cancel must not create learning data");
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Cycle);
    r.edit(RecentAction::Confirm);
    assert!(
        !path.exists(),
        "full-loop confirmation must not create learning data"
    );
    for caret in [1, 4] {
        r.doc.selected = range(caret, 0);
        r.edit(RecentAction::Open);
        r.edit(RecentAction::Confirm);
    }
    assert_eq!(r.engine.learned().get("dkssud"), Some(&Language::Korean));
    let saved: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["learned"]["dkssud"], "korean");
    let shapes = saved["shapes"].clone();
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Confirm);
    assert!(!r.engine.learned().contains_key("dkssud"));
    let saved: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["shapes"], shapes);
    let reopened = LearningEngine::new(Box::new(Diverging), Some(path));
    assert!(!reopened.learned().contains_key("dkssud"));
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn shifted_bounded_postflight_window_accepts_length_change_at_long_origin() {
    let mut r = Rig::new();
    r.doc.insert_text(&" ".repeat(3500), None);
    r.word("hello");
    r.doc.insert_text(&" ".repeat(1000), None);
    r.doc.selected = range(3501, 0);
    let mut before = r.doc.snapshot();
    before.start = 2000;
    before.text = r.doc.read(range(2000, before.document_length - 2000));
    let reply = r.session.recent_request(RecentRequest::Prepare {
        action: RecentAction::Open,
        snapshot: before,
    });
    let id = r.doc.apply(reply);
    let mut after = r.doc.snapshot();
    after.start = 2002;
    after.text = r.doc.read(range(2002, after.document_length - 2002));
    assert_eq!(
        r.session.recent_request(RecentRequest::Ack {
            id,
            snapshot: Some(after),
        }),
        RecentReply::Accepted
    );
    assert_eq!(r.doc.marked, Some(range(3500, 4)));
}

#[test]
fn failed_capture_and_invalid_id_cannot_publish_or_erase_new_receipts() {
    let mut r = Rig::new();
    for ch in "hello".chars() {
        r.session.handle(Key::Letter(ch), &mut r.doc);
    }
    r.session.commit(&mut r.doc);
    let RecentReply::Capture { id, .. } = r.session.recent_request(RecentRequest::Capture) else {
        panic!()
    };
    for invalid in ["0", "01", "-1", "18446744073709551616"] {
        assert!(matches!(
            r.session.recent_request(RecentRequest::CaptureAck {
                id: invalid.into(),
                stage: CaptureStage::Word,
                observation: None,
            }),
            RecentReply::Rejected { .. }
        ));
    }
    assert!(matches!(
        r.session.recent_request(RecentRequest::CaptureAck {
            id,
            stage: CaptureStage::Word,
            observation: None,
        }),
        RecentReply::Rejected { .. }
    ));
    r.doc.selected = range(1, 0);
    assert_eq!(r.prepare(RecentAction::Open), RecentReply::None);
}

struct LargeWord;
impl DecisionEngine for LargeWord {
    fn decide(&self, _keys: &str, _context: &DecisionContext) -> Decision {
        Decision {
            language: Language::English,
            confidence: 1.0,
            output: "a".repeat(1024),
            explanation: String::new(),
            runner_up: None,
        }
    }
    fn render(&self, keys: &str, language: Language) -> String {
        match language {
            Language::English => "a".repeat(1024),
            Language::Korean => "가".repeat(1024),
            _ => keys.to_owned(),
        }
    }
}

#[test]
fn retained_payload_evicts_before_count_limit_including_pending_copies() {
    let mut r = Rig::with_engine(Arc::new(LearningEngine::new(Box::new(LargeWord), None)));
    for _ in 0..18 {
        r.word("hello");
    }
    // Each entry carries 1024 bytes, and staging reserves its second word copy. 18 entries
    // fit the count limit but exceed the 16KiB retained payload limit.
    let mut snapshot = r.doc.snapshot();
    snapshot.text = r.doc.read(range(0, 2048));
    snapshot.selected = range(1, 0);
    assert_eq!(
        r.session.recent_request(RecentRequest::Prepare {
            action: RecentAction::Open,
            snapshot,
        }),
        RecentReply::None
    );
}

#[test]
fn dense_snapshot_growth_cannot_make_an_acknowledged_mark_unfinishable() {
    for finish in [RecentAction::Cancel, RecentAction::Confirm] {
        let mut r = Rig::with_engine(Arc::new(LearningEngine::new(Box::new(LargeWord), None)));
        let prefix = format!("{} ", "가".repeat(1500));
        let suffix = "가".repeat(1568);
        r.doc.insert_text(&prefix, None);
        // Clean Hangul keys keep the Korean alternative in the existing cycle policy.
        r.word("dkssud");
        r.doc.insert_text(&suffix, None);
        r.doc.selected = range(1502, 0);
        assert_eq!(r.doc.text.encode_utf16().count(), 4094);
        let before_bytes = r.doc.snapshot().text.len();
        r.edit(RecentAction::Cycle);
        assert!(r.doc.snapshot().text.len() > before_bytes);
        assert_eq!(r.doc.marked, Some(range(1501, 1024)));
        r.edit(RecentAction::Cycle);
        r.edit(RecentAction::Cycle);
        r.edit(finish);
        let word = if finish == RecentAction::Cancel {
            "a".repeat(1024)
        } else {
            "가".repeat(1024)
        };
        assert_eq!(r.doc.text, format!("{prefix}{word} {suffix}"));
        assert_eq!(r.doc.selected, range(2525, 0));
        assert_eq!(r.doc.marked, None);
        assert!(!r.session.recent_busy());
        if finish == RecentAction::Cancel {
            assert!(r.engine.pending().is_empty());
        }
    }
}

#[test]
fn historical_confirmation_does_not_increment_autocomplete_history() {
    let mut r = Rig::new();
    let history = Arc::new(tacit_core::History::new(None));
    r.session = InputSession::new(r.engine.clone(), AppPolicies::default(), true)
        .with_history(history.clone());
    r.session
        .recent_request(RecentRequest::Enable { enabled: true });
    r.word("hello");
    assert_eq!(history.word_count(), 1);
    r.doc.selected = range(1, 0);
    r.edit(RecentAction::Open);
    r.edit(RecentAction::Confirm);
    assert_eq!(history.word_count(), 1);
    assert_eq!(history.suggestible_count(), 0);
}

#[test]
fn idle_open_honors_escape_policy_but_cycle_opens_and_then_cycles() {
    for escape_to_app in [false, true] {
        let mut r = Rig::new();
        let policies = AppPolicies::new([(
            "test.recent-policy".into(),
            tacit_core::store::policy::Override {
                escape_to_app: Some(escape_to_app),
                ..Default::default()
            },
        )]);
        r.session = InputSession::new(r.engine.clone(), policies, true);
        r.session.activate(Some("test.recent-policy"));
        r.session
            .recent_request(RecentRequest::Enable { enabled: true });
        r.word("hello");
        r.doc.selected = range(1, 0);
        if escape_to_app {
            assert!(matches!(
                r.prepare(RecentAction::Open),
                RecentReply::Rejected { .. }
            ));
            assert_eq!(r.doc.text, "hello ");
            assert_eq!(r.doc.marked, None);
            assert!(!r.session.recent_busy());
        } else {
            r.edit(RecentAction::Open);
            assert_eq!(r.doc.text, "ㅗ디ㅣㅐ ");
            r.edit(RecentAction::Cancel);
            r.doc.selected = range(1, 0);
        }
        r.edit(RecentAction::Cycle);
        assert_eq!(r.doc.text, "ㅗ디ㅣㅐ ");
        assert_eq!(r.doc.marked, Some(range(0, 4)));
        r.edit(RecentAction::Cycle);
        assert_eq!(r.doc.text, "hello ");
        r.edit(RecentAction::Confirm);
        assert!(r.engine.pending().is_empty());
    }
}

#[test]
fn tagged_json_roundtrips_and_rejects_unknown_fields() {
    for request in [
        RecentRequest::CycleStatus,
        RecentRequest::CaptureMarkerRead { id: "2".into() },
        RecentRequest::CaptureRetireMarker {
            id: "2".into(),
            observation: CaptureObservation {
                range: range(0, 3),
                text: "한글 ".into(),
                selected: range(3, 0),
                marked: None,
            },
        },
        RecentRequest::DelimiterRead {
            selected: range(3, 0),
        },
        RecentRequest::DelimiterPrepare {
            observation: CaptureObservation {
                range: range(0, 3),
                text: "한글 ".into(),
                selected: range(3, 0),
                marked: None,
            },
            right: None,
        },
        RecentRequest::DelimiterAck {
            id: "3".into(),
            observation: None,
        },
    ] {
        let mut json = serde_json::to_value(&request).unwrap();
        assert_eq!(
            serde_json::from_value::<RecentRequest>(json.clone()).unwrap(),
            request
        );
        json["extra"] = serde_json::Value::Bool(true);
        assert!(serde_json::from_value::<RecentRequest>(json).is_err());
    }
    assert_eq!(
        serde_json::to_value(RecentRequest::CaptureMarkerRead { id: "2".into() }).unwrap()["type"],
        "capture_marker_read"
    );
    assert_eq!(
        serde_json::to_value(RecentRequest::CaptureRetireMarker {
            id: "2".into(),
            observation: CaptureObservation {
                range: range(0, 3),
                text: "한글 ".into(),
                selected: range(3, 0),
                marked: None,
            },
        })
        .unwrap()["type"],
        "capture_retire_marker"
    );
    for json in [
        r#"{"type":"capture_marker_read","id":"2","extra":true}"#,
        r#"{"type":"capture_marker_read"}"#,
        r#"{"type":"capture_marker_read","id":2}"#,
        r#"{"type":"capture_retire_marker","id":"2"}"#,
        r#"{"type":"capture_retire_marker","id":"2","observation":null}"#,
        r#"{"type":"capture_retire_marker","id":2,"observation":null}"#,
    ] {
        assert!(
            serde_json::from_str::<RecentRequest>(json).is_err(),
            "{json}"
        );
    }
    let request = RecentRequest::Prepare {
        action: RecentAction::Open,
        snapshot: Snapshot {
            document_length: 3,
            start: 0,
            text: "안녕 ".into(),
            selected: range(1, 0),
            marked: None,
        },
    };
    let json = serde_json::to_value(&request).unwrap();
    assert_eq!(json["type"], "prepare");
    assert_eq!(json["snapshot"]["marked"], serde_json::Value::Null);
    assert_eq!(
        serde_json::from_value::<RecentRequest>(json).unwrap(),
        request
    );
    assert_eq!(
        serde_json::from_str::<RecentRequest>(r#"{"type":"capture"}"#).unwrap(),
        RecentRequest::Capture
    );
    assert_eq!(
        serde_json::from_str::<RecentRequest>(r#"{"type":"invalidate"}"#).unwrap(),
        RecentRequest::Invalidate
    );
    assert!(serde_json::from_str::<RecentRequest>(r#"{"type":"capture","extra":true}"#).is_err());
    assert!(
        serde_json::from_str::<RecentRequest>(r#"{"type":"invalidate","extra":true}"#).is_err()
    );
    assert!(serde_json::from_str::<RecentRequest>(
        r#"{"type":"enable","enabled":true,"extra":true}"#
    )
    .is_err());
    assert!(serde_json::from_str::<RecentRequest>(
        r#"{"type":"capture_ack","id":"2","stage":"word","observation":null,"extra":true}"#
    )
    .is_err());
    assert!(serde_json::from_str::<RecentRequest>(
        r#"{"type":"ack","id":"2","snapshot":null,"extra":true}"#
    )
    .is_err());
    assert!(serde_json::from_str::<RecentRequest>(r#"{"type":"prepare","action":"open","escape":true,"snapshot":{"document_length":3,"start":0,"text":"안녕 ","selected":{"location":1,"length":0},"marked":null}}"#).is_err());
    assert!(
        serde_json::from_str::<RecentRequest>(r#"{"type":"ack","id":1,"snapshot":null}"#).is_err()
    );
}
