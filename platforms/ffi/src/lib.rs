//! C interface of the input method, for the macOS and Linux text services. Same contract as the
//! core bridge (`tacit_core::session::bridge`): a key, optional text before the caret, and its
//! stable UTF-16 coordinate origin go in; a string comes out — `1` if the key was consumed (else
//! `0`), then each command preceded by
//! `\u{1}`: `M<text>` set the composing text, `I<text>` commit it (replacing the composing
//! text), `B<n>` delete n UTF-16 units before the caret. Free a returned string with
//! `ts_string_free`. Nothing here unwinds into the caller.

use std::ffi::{c_char, c_int, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::Mutex;

use tacit_core::session::bridge::Ime;
use tacit_core::store::policy::Override;
use tacit_core::{make_engine, AppPolicies, InputSession, LearningEngine, Settings};
#[cfg(feature = "japanese")]
use tacit_core::{DictionaryConverter, Language};

/// The instance behind a handle from `ts_new`.
pub struct TacitHandle(Mutex<State>);

struct State {
    ime: Ime,
    dir: PathBuf,
    stamps: [Option<std::time::SystemTime>; 3],
}

fn stamps(dir: &std::path::Path) -> [Option<std::time::SystemTime>; 3] {
    ["settings.json", "apps.json", "lexicon.json"].map(|name| {
        std::fs::metadata(dir.join(name))
            .and_then(|m| m.modified())
            .ok()
    })
}

impl State {
    fn activate(&mut self, app: &str) {
        let fresh = stamps(&self.dir);
        if fresh != self.stamps {
            self.ime.reset();
            self.ime.replace_session(session_in(&self.dir));
            self.stamps = fresh;
        }
        self.ime.activate(app);
    }
}

fn text(s: *const c_char) -> String {
    if s.is_null() {
        return String::new();
    }
    // SAFETY: the caller passes a NUL-terminated string that stays valid for this call.
    unsafe { CStr::from_ptr(s) }.to_string_lossy().into_owned()
}

fn optional_text(s: *const c_char) -> Option<String> {
    (!s.is_null()).then(|| text(s))
}

fn with<R>(h: *mut TacitHandle, fallback: R, f: impl FnOnce(&mut State) -> R) -> R {
    if h.is_null() {
        return fallback;
    }
    // SAFETY: `h` comes from `ts_new` and is used until `ts_free`.
    let handle = unsafe { &*h };
    catch_unwind(AssertUnwindSafe(|| {
        f(&mut handle.0.lock().unwrap_or_else(|e| e.into_inner()))
    }))
    .unwrap_or(fallback)
}

fn reply(s: String) -> *mut c_char {
    CString::new(s.replace('\0', "")).map_or(std::ptr::null_mut(), CString::into_raw)
}

/// The typing session the way the Windows text service builds it: the languages from
/// settings.json whose packs are installed, the app rules, the kana→kanji converter. With no
/// language available every key goes through as typed.
fn session_in(dir: &std::path::Path) -> InputSession {
    let settings = Settings::load(Some(&dir.join("settings.json")));
    tacit_core::pack::refresh_for(tacit_core::pack_dirs(), &settings.languages);
    let mut policies = AppPolicies::load(Some(&dir.join("apps.json")));
    let lexicon = Some(dir.join("lexicon.json"));
    let (_languages, engine) = match settings.languages.available() {
        Some(languages) => {
            let engine: std::sync::Arc<LearningEngine> = make_engine(lexicon, &languages);
            (languages, engine)
        }
        None => {
            policies = AppPolicies::new([(
                AppPolicies::DEFAULT_KEY.to_string(),
                Override {
                    enabled: Some(false),
                    ..Override::default()
                },
            )]);
            let languages = tacit_core::Languages::legacy(false);
            (languages.clone(), make_engine(None, &languages))
        }
    };
    #[allow(unused_mut)]
    let mut session = InputSession::new(engine, policies, settings.return_confirms_only);
    #[cfg(feature = "japanese")]
    if _languages.contains(Language::Japanese) && tacit_core::pack::available(Language::Japanese) {
        let learning = Some(dir.join("kanji_learning.json"));
        session = session.with_japanese(
            std::sync::Arc::new(DictionaryConverter::new(learning)),
            settings.live_conversion,
        );
    }
    #[cfg(feature = "japanese")]
    session.set_full_width_digits(settings.full_width_digits);
    #[cfg(feature = "japanese")]
    session.set_full_width_space(settings.full_width_space);
    session
}

/// A new input method over the settings, apps and lexicon in `dir` (NULL or "": the user's
/// usual folder). NULL on failure.
#[no_mangle]
pub extern "C" fn ts_new(dir: *const c_char) -> *mut TacitHandle {
    let dir = Some(text(dir))
        .filter(|d| !d.is_empty())
        .map(PathBuf::from)
        .or_else(tacit_core::support_dir);
    let Some(dir) = dir else {
        return std::ptr::null_mut();
    };
    catch_unwind(|| {
        let ime = Ime::with_session(session_in(&dir));
        let state = State {
            ime,
            stamps: stamps(&dir),
            dir,
        };
        Box::into_raw(Box::new(TacitHandle(Mutex::new(state))))
    })
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
/// # Safety
/// `h` is NULL or from `ts_new`, and is not used afterwards.
pub unsafe extern "C" fn ts_free(h: *mut TacitHandle) {
    if !h.is_null() {
        // SAFETY: the handle is not used after this call.
        drop(unsafe { Box::from_raw(h) });
    }
}

#[no_mangle]
/// # Safety
/// `s` is NULL or a string this library returned, and is not used afterwards.
pub unsafe extern "C" fn ts_string_free(s: *mut c_char) {
    if !s.is_null() {
        // SAFETY: `s` came from this library's `reply`.
        drop(unsafe { CString::from_raw(s) });
    }
}

/// A new text field in the program `app` (picks its rule; NULL or "" for unknown).
#[no_mangle]
pub extern "C" fn ts_activate(h: *mut TacitHandle, app: *const c_char) {
    let app = text(app);
    with(h, (), |state| state.activate(&app));
}

/// `kind`: 0 letter, 1 printable, 2 delete, 3 escape, 4 cycle, 5 enter, 6 tab, else other.
#[no_mangle]
pub extern "C" fn ts_key(
    h: *mut TacitHandle,
    kind: c_int,
    ch: u32,
    before: *const c_char,
    before_start: i64,
) -> *mut c_char {
    let (ch, before) = (char::from_u32(ch).unwrap_or('\0'), optional_text(before));
    let before_start = usize::try_from(before_start).ok();
    reply(with(h, "0".to_string(), |state| {
        state.ime.key(kind, ch, before.as_deref(), before_start)
    }))
}

#[no_mangle]
pub extern "C" fn ts_reset(h: *mut TacitHandle) {
    with(h, (), |state| state.ime.reset());
}

#[no_mangle]
pub extern "C" fn ts_toggle_pause(
    h: *mut TacitHandle,
    before: *const c_char,
    before_start: i64,
) -> *mut c_char {
    let before = optional_text(before);
    let before_start = usize::try_from(before_start).ok();
    reply(with(h, "0".to_string(), |state| {
        state.ime.toggle_pause(before.as_deref(), before_start)
    }))
}

/// Strict historical requests use at most 64 KiB before the terminating NUL. Unlike ordinary
/// context strings, malformed UTF-8 is never replaced. The caller owns readable storage up to
/// its first NUL (or limit + 1 bytes for an oversized/unterminated request).
fn reconversion_text(request: *const c_char) -> Option<String> {
    if request.is_null() {
        return None;
    }
    for length in 0..=tacit_core::session::RECENT_WIRE_LIMIT {
        // SAFETY: the C caller supplies readable request storage as documented above.
        if unsafe { *request.add(length) } == 0 {
            // SAFETY: all `length` bytes were inspected before the terminating NUL.
            let bytes = unsafe { std::slice::from_raw_parts(request.cast::<u8>(), length) };
            return std::str::from_utf8(bytes).ok().map(str::to_owned);
        }
    }
    None
}

/// Returns a proposal only. The handle lock is released before native application/observation.
#[no_mangle]
pub extern "C" fn ts_reconversion(h: *mut TacitHandle, request: *const c_char) -> *mut c_char {
    reply(with(
        h,
        r#"{"status":"error","reason":"unavailable"}"#.into(),
        |state| {
            match reconversion_text(request) {
                Some(request) => state.ime.reconversion(&request),
                None => state.ime.reconversion(""), // malformed input also invalidates ownership
            }
        },
    ))
}

/// Same-field ordinary composition termination; returns the existing consumed/M/I/B protocol.
#[no_mangle]
pub extern "C" fn ts_end_composition(h: *mut TacitHandle) -> *mut c_char {
    reply(with(h, "0".into(), |state| state.ime.end_composition()))
}

/// Secure/anomalous teardown without client reads, edits, finalization or learning.
#[no_mangle]
pub extern "C" fn ts_discard(h: *mut TacitHandle) {
    with(h, (), |state| state.ime.discard());
}

#[no_mangle]
pub extern "C" fn ts_paused(h: *mut TacitHandle) -> c_int {
    with(h, false, |state| state.ime.paused()) as c_int
}

#[no_mangle]
pub extern "C" fn ts_is_converting(h: *mut TacitHandle) -> c_int {
    with(h, false, |state| state.ime.is_converting()) as c_int
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ops::Range;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{Duration, SystemTime};

    static NEXT_DIR: AtomicU64 = AtomicU64::new(0);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new() -> Self {
            loop {
                let id = NEXT_DIR.fetch_add(1, Ordering::Relaxed);
                let path =
                    std::env::temp_dir().join(format!("tacit-ffi-{}-{id}", std::process::id()));
                match std::fs::create_dir(&path) {
                    Ok(()) => return Self(path),
                    Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                    Err(error) => panic!("create test directory: {error}"),
                }
            }
        }

        fn path(&self) -> &std::path::Path {
            &self.0
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    struct Fixture {
        handle: *mut TacitHandle,
        _dir: TempDir,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = TempDir::new();
            std::fs::write(
                dir.path().join("settings.json"),
                br#"{"languages":["en","ko"],"returnConfirmsOnly":true}"#,
            )
            .unwrap();
            Self::from_dir(dir)
        }

        fn from_dir(dir: TempDir) -> Self {
            let dir_c = CString::new(dir.path().to_string_lossy().as_bytes()).unwrap();
            let handle = ts_new(dir_c.as_ptr());
            assert!(!handle.is_null());
            ts_activate(handle, std::ptr::null());
            Self { handle, _dir: dir }
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            if !self.handle.is_null() {
                unsafe { ts_free(self.handle) };
                self.handle = std::ptr::null_mut();
            }
        }
    }

    fn result(p: *mut c_char) -> String {
        assert!(!p.is_null());
        // SAFETY: `p` is a string this library just returned.
        let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
        unsafe { ts_string_free(p) };
        s
    }

    fn call_at(
        h: *mut TacitHandle,
        kind: c_int,
        ch: char,
        before: Option<&str>,
        before_start: i64,
    ) -> String {
        let before = before.map(|before| CString::new(before).unwrap());
        let before = before
            .as_ref()
            .map_or(std::ptr::null(), |before| before.as_ptr());
        result(ts_key(h, kind, ch as u32, before, before_start))
    }

    fn toggle_at(h: *mut TacitHandle, before: Option<&str>, before_start: i64) -> String {
        let before = before.map(|before| CString::new(before).unwrap());
        let before = before
            .as_ref()
            .map_or(std::ptr::null(), |before| before.as_ptr());
        result(ts_toggle_pause(h, before, before_start))
    }

    /// A tiny UTF-16 editor that replays the actual bridge protocol and native key passthrough.
    struct Editor {
        units: Vec<u16>,
        cursor: usize,
        selected_length: usize,
        marked: Option<Range<usize>>,
        document_origin: usize,
    }

    impl Editor {
        fn new(before: &str, document_origin: usize) -> Self {
            let units: Vec<u16> = before.encode_utf16().collect();
            let cursor = units.len();
            Self {
                units,
                cursor,
                selected_length: 0,
                marked: None,
                document_origin,
            }
        }

        fn text(&self) -> String {
            String::from_utf16(&self.units).expect("test editor text stays valid UTF-16")
        }

        fn before_window(&self) -> (String, i64) {
            let mut start = self.cursor.saturating_sub(64);
            if start > 0 && start < self.cursor && (0xdc00..=0xdfff).contains(&self.units[start]) {
                start -= 1;
            }
            let text = String::from_utf16(&self.units[start..self.cursor])
                .expect("window must not split a surrogate pair");
            let absolute = self.document_origin.checked_add(start).unwrap();
            (text, i64::try_from(absolute).unwrap())
        }

        fn composition_origin(&self) -> i64 {
            let local = self
                .marked
                .as_ref()
                .map_or(self.cursor, |range| range.start);
            i64::try_from(self.document_origin.checked_add(local).unwrap()).unwrap()
        }

        fn apply(&mut self, reply: &str) -> bool {
            let mut commands = reply.split('\u{1}');
            let consumed = match commands.next() {
                Some("1") => true,
                Some("0") => false,
                other => panic!("invalid consumed flag {other:?}"),
            };
            for command in commands {
                let Some(tag) = command.chars().next() else {
                    panic!("empty command");
                };
                let rest = &command[tag.len_utf8()..];
                match tag {
                    'M' | 'I' => {
                        let target = self
                            .marked
                            .take()
                            .unwrap_or(self.cursor..self.cursor + self.selected_length);
                        assert!(target.start <= target.end && target.end <= self.units.len());
                        let inserted: Vec<u16> = rest.encode_utf16().collect();
                        self.units.splice(target.clone(), inserted.iter().copied());
                        self.cursor = target.start + inserted.len();
                        self.selected_length = 0;
                        if tag == 'M' && !inserted.is_empty() {
                            self.marked = Some(target.start..self.cursor);
                        }
                    }
                    'B' => {
                        assert_eq!(
                            self.selected_length, 0,
                            "relative deletion requires collapsed selection"
                        );
                        let count: usize = rest.parse().expect("B count must be UTF-16 units");
                        let old_cursor = self.cursor;
                        let start = old_cursor
                            .checked_sub(count)
                            .expect("B deletes before caret");
                        self.units.drain(start..old_cursor);
                        self.cursor = start;
                        if let Some(marked) = self.marked.take() {
                            if marked.end <= start {
                                self.marked = Some(marked);
                            } else if marked.start >= old_cursor {
                                self.marked = Some(marked.start - count..marked.end - count);
                            } else if marked.start >= start {
                                let remaining = marked.end.saturating_sub(old_cursor);
                                if remaining > 0 {
                                    self.marked = Some(start..start + remaining);
                                }
                            }
                        }
                    }
                    other => panic!("unexpected bridge command tag {other:?}"),
                }
            }
            consumed
        }

        fn native_key(&mut self, kind: c_int, ch: char) {
            match kind {
                0 | 1 => {
                    let mut buffer = [0; 2];
                    let inserted = ch.encode_utf16(&mut buffer);
                    self.units.splice(
                        self.cursor..self.cursor + self.selected_length,
                        inserted.iter().copied(),
                    );
                    self.cursor += inserted.len();
                    self.selected_length = 0;
                }
                2 if self.selected_length > 0 => {
                    self.units
                        .drain(self.cursor..self.cursor + self.selected_length);
                    self.selected_length = 0;
                }
                2 if self.cursor > 0 => {
                    self.cursor -= 1;
                    self.units.remove(self.cursor);
                }
                _ => {}
            }
        }

        fn dispatch(
            &mut self,
            h: *mut TacitHandle,
            kind: c_int,
            ch: char,
            before: Option<&str>,
            before_start: i64,
        ) -> String {
            let reply = call_at(h, kind, ch, before, before_start);
            let consumed = self.apply(&reply);
            if !consumed {
                self.native_key(kind, ch);
            }
            reply
        }

        fn press_known(&mut self, h: *mut TacitHandle, kind: c_int, ch: char) -> String {
            let (before, origin) = self.before_window();
            self.dispatch(h, kind, ch, Some(&before), origin)
        }

        fn press_local(&mut self, h: *mut TacitHandle, kind: c_int, ch: char) -> String {
            let origin = self.composition_origin();
            self.dispatch(h, kind, ch, None, origin)
        }

        fn press_unknown(&mut self, h: *mut TacitHandle, kind: c_int, ch: char) -> String {
            self.dispatch(h, kind, ch, None, -1)
        }

        fn press_unlocated_context(
            &mut self,
            h: *mut TacitHandle,
            kind: c_int,
            ch: char,
        ) -> String {
            let (before, _) = self.before_window();
            self.dispatch(h, kind, ch, Some(&before), -1)
        }

        fn type_known(&mut self, h: *mut TacitHandle, text: &str) {
            for ch in text.chars() {
                let kind = if ch.is_ascii_alphabetic() { 0 } else { 1 };
                self.press_known(h, kind, ch);
            }
        }

        fn type_unknown(&mut self, h: *mut TacitHandle, text: &str) {
            for ch in text.chars() {
                let kind = if ch.is_ascii_alphabetic() { 0 } else { 1 };
                self.press_unknown(h, kind, ch);
            }
        }

        fn append_external(&mut self, text: &str) {
            let old_len = self.units.len();
            self.units
                .splice(self.cursor..self.cursor, text.encode_utf16());
            self.cursor += self.units.len() - old_len;
        }
    }

    // These helpers intentionally exercise the exported C boundary without introducing a new
    // dependency. Replies used here contain simple scalar strings; snapshots escape input text.
    fn quoted(text: &str) -> String {
        let mut out = String::from("\"");
        for ch in text.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                ch if ch.is_control() => out.push_str(&format!("\\u{:04x}", ch as u32)),
                ch => out.push(ch),
            }
        }
        out.push('"');
        out
    }

    fn wire(h: *mut TacitHandle, request: &str) -> String {
        let request = CString::new(request).unwrap();
        result(ts_reconversion(h, request.as_ptr()))
    }

    fn assert_status(reply: &str, status: &str) {
        assert!(
            reply.contains(&format!("\"status\":\"{status}\"")),
            "{reply}"
        );
    }

    fn string_field<'a>(reply: &'a str, field: &str) -> &'a str {
        let start = format!("\"{field}\":\"");
        let value = reply.split_once(&start).expect("string field").1;
        let value = value.split_once('"').expect("closing quote").0;
        assert!(!value.contains('\\'), "helper expects an unescaped scalar");
        value
    }

    fn number_field(reply: &str, field: &str) -> i64 {
        let start = format!("\"{field}\":");
        reply
            .split_once(&start)
            .expect("number field")
            .1
            .split([',', '}'])
            .next()
            .unwrap()
            .parse()
            .unwrap()
    }

    fn range_json(location: i64, length: i64) -> String {
        format!("{{\"location\":{location},\"length\":{length}}}")
    }

    fn enable_recent(h: *mut TacitHandle) {
        assert_status(&wire(h, r#"{"type":"enable","enabled":true}"#), "accepted");
    }

    impl Editor {
        fn snapshot(&self) -> String {
            let selected = range_json(
                (self.document_origin + self.cursor) as i64,
                self.selected_length as i64,
            );
            let marked = self.marked.as_ref().map_or_else(
                || "null".into(),
                |r| {
                    range_json(
                        (self.document_origin + r.start) as i64,
                        (r.end - r.start) as i64,
                    )
                },
            );
            format!("{{\"document_length\":{},\"start\":{},\"text\":{},\"selected\":{selected},\"marked\":{marked}}}",
                self.document_origin + self.units.len(), self.document_origin, quoted(&self.text()))
        }

        fn prepare(&self, h: *mut TacitHandle, action: &str) -> String {
            wire(
                h,
                &format!(
                    "{{\"type\":\"prepare\",\"action\":\"{action}\",\"snapshot\":{}}}",
                    self.snapshot()
                ),
            )
        }

        fn ack(&self, h: *mut TacitHandle, edit: &str) -> String {
            wire(
                h,
                &format!(
                    "{{\"type\":\"ack\",\"id\":{},\"snapshot\":{}}}",
                    quoted(string_field(edit, "id")),
                    self.snapshot()
                ),
            )
        }

        fn apply_recent(&mut self, edit: &str) {
            assert_status(edit, "edit");
            assert_eq!(
                self.selected_length, 0,
                "historical edits require collapsed selection"
            );
            let start = usize::try_from(number_field(edit, "location"))
                .unwrap()
                .checked_sub(self.document_origin)
                .unwrap();
            let length = usize::try_from(number_field(edit, "length")).unwrap();
            let end = start.checked_add(length).unwrap();
            assert!(end <= self.units.len());
            String::from_utf16(&self.units[..start]).expect("scalar start");
            String::from_utf16(&self.units[start..end]).expect("scalar end");
            if let Some(marked) = &self.marked {
                assert_eq!(
                    marked,
                    &(start..end),
                    "active edit replaces exactly its mark"
                );
            }
            let inserted: Vec<u16> = string_field(edit, "text").encode_utf16().collect();
            self.units.splice(start..end, inserted.iter().copied());
            self.cursor = start + inserted.len();
            assert_eq!(
                number_field(edit, "caret"),
                (self.document_origin + self.cursor) as i64
            );
            self.marked = match string_field(edit, "action") {
                "mark" => Some(start..self.cursor),
                "insert" => None,
                other => panic!("invalid edit action {other}"),
            };
        }

        fn settle_capture(&self, h: *mut TacitHandle) -> Option<String> {
            let capture = wire(h, r#"{"type":"capture"}"#);
            if capture.contains("\"status\":\"none\"") {
                return None;
            }
            assert_status(&capture, "capture");
            let location = number_field(&capture, "location");
            let mut length = number_field(&capture, "length");
            if string_field(&capture, "stage") == "boundary" {
                length += string_field(&capture, "boundary").encode_utf16().count() as i64;
            }
            let start = usize::try_from(location).unwrap() - self.document_origin;
            let text = String::from_utf16(&self.units[start..start + length as usize]).unwrap();
            let marked = self.marked.as_ref().map_or_else(
                || "null".into(),
                |r| {
                    range_json(
                        (self.document_origin + r.start) as i64,
                        (r.end - r.start) as i64,
                    )
                },
            );
            let observation = format!(
                "{{\"range\":{},\"text\":{},\"selected\":{},\"marked\":{marked}}}",
                range_json(location, length),
                quoted(&text),
                range_json(
                    (self.document_origin + self.cursor) as i64,
                    self.selected_length as i64
                )
            );
            let ack = wire(h, &format!("{{\"type\":\"capture_ack\",\"id\":{},\"stage\":{},\"observation\":{observation}}}",
                quoted(string_field(&capture, "id")), quoted(string_field(&capture, "stage"))));
            assert_status(&ack, "accepted");
            Some(capture)
        }

        fn press_captured(&mut self, h: *mut TacitHandle, kind: c_int, ch: char) {
            self.settle_capture(h);
            let (before, origin) = self.before_window();
            let out = call_at(h, kind, ch, Some(&before), origin);
            let consumed = self.apply(&out);
            self.settle_capture(h); // word receipt before the host inserts its delimiter
            if !consumed {
                self.native_key(kind, ch);
            }
        }

        fn type_captured(&mut self, h: *mut TacitHandle, text: &str) {
            for ch in text.chars() {
                self.press_captured(h, if ch.is_ascii_alphabetic() { 0 } else { 1 }, ch);
            }
        }
    }

    fn owned_word() -> (Fixture, Editor) {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("앞😀 ", 0);
        editor.type_captured(fixture.handle, "dkssud hello ");
        editor.settle_capture(fixture.handle);
        editor.cursor = "앞😀 ".encode_utf16().count() + 1;
        (fixture, editor)
    }

    #[test]
    fn native_delete_space_receipt_through_json_exports() {
        for wrong in [false, true] {
            let fixture = Fixture::new();
            enable_recent(fixture.handle);
            let mut editor = Editor::new("앞😀 ", 0);
            editor.type_captured(fixture.handle, "dkssud ");
            editor.settle_capture(fixture.handle);
            let (before, origin) = editor.before_window();
            let result = call_at(fixture.handle, 2, '\0', Some(&before), origin);
            assert!(!editor.apply(&result));
            let ready = wire(
                fixture.handle,
                &format!(
                    "{{\"type\":\"delete_prepare\",\"snapshot\":{}}}",
                    editor.snapshot()
                ),
            );
            assert_status(&ready, "delete_ready");
            editor.native_key(2, '\0');
            let snapshot = if wrong {
                "null".into()
            } else {
                editor.snapshot()
            };
            let ack = wire(
                fixture.handle,
                &format!(
                    "{{\"type\":\"delete_ack\",\"id\":{},\"snapshot\":{snapshot}}}",
                    quoted(string_field(&ready, "id"))
                ),
            );
            assert_status(&ack, if wrong { "rejected" } else { "accepted" });
            let edit = editor.prepare(fixture.handle, "cycle");
            assert_status(&edit, if wrong { "none" } else { "edit" });
            if wrong {
                assert_eq!(editor.text(), "앞😀 안녕");
                assert!(editor.marked.is_none());
            } else {
                editor.apply_recent(&edit);
                assert_status(&editor.ack(fixture.handle, &edit), "accepted");
                assert_eq!(editor.text(), "앞😀 dkssud");
            }
        }
    }

    // Exercise the same two-phase receipt as a native host: the snapshot is taken
    // after the core passes Delete through, but before the host mutates the text.
    fn prepare_host_delete(editor: &mut Editor, h: *mut TacitHandle) -> String {
        let (before, origin) = editor.before_window();
        let reply = call_at(h, 2, '\0', Some(&before), origin);
        assert!(
            !editor.apply(&reply),
            "Delete must pass through to the host"
        );
        let ready = wire(
            h,
            &format!(
                "{{\"type\":\"delete_prepare\",\"snapshot\":{}}}",
                editor.snapshot()
            ),
        );
        assert_status(&ready, "delete_ready");
        ready
    }

    fn ack_host_delete(editor: &Editor, h: *mut TacitHandle, ready: &str) -> String {
        wire(
            h,
            &format!(
                "{{\"type\":\"delete_ack\",\"id\":{},\"snapshot\":{}}}",
                quoted(string_field(ready, "id")),
                editor.snapshot()
            ),
        )
    }

    #[test]
    fn repeated_host_deletes_preserve_owned_word_and_suffix_through_json() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("앞😀 ", 0);
        editor.type_captured(fixture.handle, "dkssud  ");
        editor.settle_capture(fixture.handle);
        editor.append_external(" suffix");
        editor.cursor -= " suffix".encode_utf16().count();
        assert_eq!(editor.text(), "앞😀 안녕   suffix");

        for expected in ["앞😀 안녕  suffix", "앞😀 안녕 suffix"] {
            let ready = prepare_host_delete(&mut editor, fixture.handle);
            editor.native_key(2, '\0');
            assert_eq!(editor.text(), expected);
            assert_status(
                &ack_host_delete(&editor, fixture.handle, &ready),
                "accepted",
            );
        }
        let edit = editor.prepare(fixture.handle, "cycle");
        assert_status(&edit, "edit");
        assert_eq!(string_field(&edit, "action"), "mark");
        assert_eq!(string_field(&edit, "text"), "dkssud");
        editor.apply_recent(&edit);
        assert_status(&editor.ack(fixture.handle, &edit), "accepted");
        assert_eq!(editor.text(), "앞😀 dkssud suffix");
        assert_eq!(editor.marked, Some(4..10));
        assert_eq!(editor.cursor, 10);
    }

    #[test]
    fn host_delete_retains_unique_owned_word_key_prefix_through_json() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("", 0);
        editor.type_captured(fixture.handle, "dkssud ");
        editor.settle_capture(fixture.handle);
        assert_eq!(editor.text(), "안녕 ");
        for expected in ["안녕", "안"] {
            let ready = prepare_host_delete(&mut editor, fixture.handle);
            editor.native_key(2, '\0');
            assert_eq!(editor.text(), expected);
            assert_status(
                &ack_host_delete(&editor, fixture.handle, &ready),
                "accepted",
            );
        }
        let edit = editor.prepare(fixture.handle, "cycle");
        assert_status(&edit, "edit");
        assert_eq!(string_field(&edit, "text"), "dks");
        assert_eq!(string_field(&edit, "action"), "mark");
        editor.apply_recent(&edit);
        assert_status(&editor.ack(fixture.handle, &edit), "accepted");
        assert_eq!(editor.text(), "dks");
        assert_eq!(editor.marked, Some(0..3));
    }

    #[test]
    fn stale_host_delete_ack_preserves_newer_pending_receipt_through_json() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("", 0);
        editor.type_captured(fixture.handle, "dkssud  ");
        editor.settle_capture(fixture.handle);
        let first = prepare_host_delete(&mut editor, fixture.handle);
        editor.native_key(2, '\0');
        assert_status(
            &ack_host_delete(&editor, fixture.handle, &first),
            "accepted",
        );
        let second = prepare_host_delete(&mut editor, fixture.handle);
        assert_ne!(string_field(&first, "id"), string_field(&second, "id"));
        editor.native_key(2, '\0');
        assert_status(
            &ack_host_delete(&editor, fixture.handle, &first),
            "rejected",
        );
        assert_status(
            &ack_host_delete(&editor, fixture.handle, &second),
            "accepted",
        );
        let edit = editor.prepare(fixture.handle, "cycle");
        assert_status(&edit, "edit");
        editor.apply_recent(&edit);
        assert_status(&editor.ack(fixture.handle, &edit), "accepted");
        assert_eq!(editor.text(), "dkssud");
    }

    #[test]
    fn reconversion_word_end_through_real_json_exports() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("", 0);
        editor.type_captured(fixture.handle, "dkssud hello ");
        editor.settle_capture(fixture.handle);
        assert_eq!(editor.text(), "안녕 hello ");
        assert!(editor.marked.is_none());

        for cursor in [0, 3] {
            editor.cursor = cursor;
            assert_status(&editor.prepare(fixture.handle, "open"), "none");
            assert_eq!(editor.text(), "안녕 hello ");
        }
        editor.cursor = 1;
        editor.selected_length = 1;
        let selection = editor.prepare(fixture.handle, "open");
        assert_status(&selection, "rejected");
        assert!(selection.contains("selection"));
        assert_eq!(editor.text(), "안녕 hello ");
        editor.cursor = 2;
        editor.selected_length = 0;
        let open = editor.prepare(fixture.handle, "open");
        assert_status(&open, "edit");
        assert_eq!(number_field(&open, "location"), 0);
        assert_eq!(number_field(&open, "length"), 2);
        assert_eq!(number_field(&open, "caret"), 6);
        assert_eq!(string_field(&open, "action"), "mark");
        assert_eq!(string_field(&open, "text"), "dkssud");
        editor.apply_recent(&open);
        assert_status(&editor.ack(fixture.handle, &open), "accepted");
        assert_eq!(editor.text(), "dkssud hello ");
        assert_eq!(editor.marked, Some(0..6));
        assert_eq!(editor.cursor, 6);

        let cycle = editor.prepare(fixture.handle, "cycle");
        assert_eq!(number_field(&cycle, "location"), 0);
        assert_eq!(number_field(&cycle, "length"), 6);
        assert_eq!(number_field(&cycle, "caret"), 2);
        editor.apply_recent(&cycle);
        assert_status(&editor.ack(fixture.handle, &cycle), "accepted");
        assert_eq!(editor.text(), "안녕 hello ");
        assert_eq!(editor.marked, Some(0..2));
        assert_eq!(editor.cursor, 2);

        let cancel = editor.prepare(fixture.handle, "cancel");
        editor.apply_recent(&cancel);
        assert_status(&editor.ack(fixture.handle, &cancel), "accepted");
        assert_eq!(editor.text(), "안녕 hello ");
        assert!(editor.marked.is_none());
        assert_eq!(editor.cursor, 2);

        let open = editor.prepare(fixture.handle, "open");
        assert_eq!(number_field(&open, "location"), 0);
        assert_eq!(number_field(&open, "length"), 2);
        assert_eq!(number_field(&open, "caret"), 6);
        editor.apply_recent(&open);
        assert_status(&editor.ack(fixture.handle, &open), "accepted");
        let confirm = editor.prepare(fixture.handle, "confirm");
        editor.apply_recent(&confirm);
        assert_status(&editor.ack(fixture.handle, &confirm), "accepted");
        assert_eq!(editor.text(), "dkssud hello ");
        assert!(editor.marked.is_none());
        assert_eq!(editor.cursor, 6);

        let reopen = editor.prepare(fixture.handle, "open");
        assert_eq!(number_field(&reopen, "location"), 0);
        assert_eq!(number_field(&reopen, "length"), 6);
        assert_eq!(number_field(&reopen, "caret"), 2);
        editor.apply_recent(&reopen);
        assert_status(&editor.ack(fixture.handle, &reopen), "accepted");
        assert_eq!(editor.text(), "안녕 hello ");
        assert_eq!(editor.marked, Some(0..2));
        assert_eq!(editor.cursor, 2);
        let cancel = editor.prepare(fixture.handle, "cancel");
        editor.apply_recent(&cancel);
        assert_status(&editor.ack(fixture.handle, &cancel), "accepted");
        assert_eq!(editor.text(), "dkssud hello ");
        assert!(editor.marked.is_none());
        assert_eq!(editor.cursor, 6);
    }

    #[test]
    fn historical_cycle_cancel_and_confirm_replay_exact_native_edits() {
        let (fixture, mut editor) = owned_word();
        let original = editor.text();
        let lexicon = fixture._dir.path().join("lexicon.json");
        let before = std::fs::read(&lexicon).ok();
        let open = editor.prepare(fixture.handle, "open");
        editor.apply_recent(&open);
        assert_status(&editor.ack(fixture.handle, &open), "accepted");
        assert_eq!(std::fs::read(&lexicon).ok(), before, "open never learns");
        let cycle = editor.prepare(fixture.handle, "cycle");
        editor.apply_recent(&cycle);
        assert_status(&editor.ack(fixture.handle, &cycle), "accepted");
        let cancel = editor.prepare(fixture.handle, "cancel");
        editor.apply_recent(&cancel);
        assert_status(&editor.ack(fixture.handle, &cancel), "accepted");
        assert_eq!(editor.text(), original);
        assert!(editor.marked.is_none());
        assert_eq!(editor.cursor, "앞😀 안녕".encode_utf16().count());
        assert_eq!(std::fs::read(&lexicon).ok(), before, "cancel never learns");

        editor.cursor -= 1;
        let open = editor.prepare(fixture.handle, "open");
        editor.apply_recent(&open);
        assert_status(&editor.ack(fixture.handle, &open), "accepted");
        let confirm = editor.prepare(fixture.handle, "confirm");
        editor.apply_recent(&confirm);
        assert_status(&editor.ack(fixture.handle, &confirm), "accepted");
        assert_eq!(editor.text(), "앞😀 dkssud hello ");
        assert!(editor.marked.is_none());
        assert_eq!(editor.cursor, "앞😀 dkssud".encode_utf16().count());
        let saved =
            std::fs::read(&lexicon).expect("changed acknowledged confirmation persists learning");
        assert_ne!(Some(&saved), before.as_ref());
        assert_status(&editor.ack(fixture.handle, &confirm), "rejected");
        assert_eq!(
            std::fs::read(&lexicon).unwrap(),
            saved,
            "replay cannot learn twice"
        );
        let path = CString::new(fixture._dir.path().to_string_lossy().as_bytes()).unwrap();
        let reopened = ts_new(path.as_ptr());
        assert!(!reopened.is_null());
        unsafe { ts_free(reopened) };
        assert_eq!(
            std::fs::read(&lexicon).unwrap(),
            saved,
            "loading must preserve saved evidence"
        );
    }

    #[test]
    fn full_loop_confirmation_does_not_persist_correction_evidence() {
        let (fixture, mut editor) = owned_word();
        let original = editor.text();
        let lexicon = fixture._dir.path().join("lexicon.json");
        let before = std::fs::read(&lexicon).ok();
        let open = editor.prepare(fixture.handle, "cycle");
        editor.apply_recent(&open);
        assert_status(&editor.ack(fixture.handle, &open), "accepted");
        for _ in 0..4 {
            let cycle = editor.prepare(fixture.handle, "cycle");
            editor.apply_recent(&cycle);
            assert_status(&editor.ack(fixture.handle, &cycle), "accepted");
            if editor.text() == original {
                break;
            }
        }
        assert_eq!(
            editor.text(),
            original,
            "supported renderings form a bounded cycle"
        );
        let confirm = editor.prepare(fixture.handle, "confirm");
        editor.apply_recent(&confirm);
        assert_status(&editor.ack(fixture.handle, &confirm), "accepted");
        assert_eq!(std::fs::read(&lexicon).ok(), before);
        assert!(editor.marked.is_none());
    }

    #[test]
    fn historical_pending_and_open_block_ordinary_bypasses() {
        let (fixture, mut editor) = owned_word();
        let edit = editor.prepare(fixture.handle, "open");
        let before = editor.text();
        for acknowledged in [false, true] {
            if acknowledged {
                editor.apply_recent(&edit);
                assert_status(&editor.ack(fixture.handle, &edit), "accepted");
            }
            assert_eq!(call_at(fixture.handle, 0, 'x', Some("mismatch"), 0), "1");
            assert_eq!(toggle_at(fixture.handle, None, -1), "1");
            assert_eq!(result(ts_end_composition(fixture.handle)), "1");
            assert_eq!(ts_paused(fixture.handle), 0);
        }
        assert_ne!(editor.text(), before);
        assert_eq!(editor.text(), "앞😀 dkssud hello ");
    }

    #[test]
    fn stale_ack_cannot_settle_or_clear_a_newer_pending_edit() {
        let (fixture, mut editor) = owned_word();
        let first = editor.prepare(fixture.handle, "cycle");
        editor.apply_recent(&first);
        assert_status(&editor.ack(fixture.handle, &first), "accepted");
        let cancel = editor.prepare(fixture.handle, "cancel");
        editor.apply_recent(&cancel);
        assert_status(&editor.ack(fixture.handle, &cancel), "accepted");
        editor.cursor -= 1;
        let newer = editor.prepare(fixture.handle, "cycle");
        assert_status(&newer, "edit");
        assert_ne!(string_field(&first, "id"), string_field(&newer, "id"));
        assert_status(&editor.ack(fixture.handle, &first), "rejected");
        assert_eq!(call_at(fixture.handle, 0, 'x', None, -1), "1");
        editor.apply_recent(&newer);
        assert_status(&editor.ack(fixture.handle, &newer), "accepted");
        assert_eq!(editor.text(), "앞😀 dkssud hello ");
    }

    #[test]
    fn same_handle_engine_reload_never_reuses_capture_or_edit_receipts() {
        let dir = TempDir::new();
        let settings = dir.path().join("settings.json");
        std::fs::write(
            &settings,
            br#"{"languages":["en","ko"],"returnConfirmsOnly":true}"#,
        )
        .unwrap();
        let set_stamp = |seconds| {
            let file = std::fs::OpenOptions::new()
                .write(true)
                .open(&settings)
                .unwrap();
            file.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(seconds))
                .unwrap();
        };
        set_stamp(0);
        let fixture = Fixture::from_dir(dir);
        enable_recent(fixture.handle);
        let mut old_editor = Editor::new("", 0);
        old_editor.type_known(fixture.handle, "dkssud");
        old_editor.apply(&result(ts_end_composition(fixture.handle)));
        let old_capture = old_editor.settle_capture(fixture.handle).unwrap();
        old_editor.cursor = 1;
        let old_edit = old_editor.prepare(fixture.handle, "cycle");
        old_editor.apply_recent(&old_edit);
        // Leave this old edit pending. Its exact postflight will match the fresh edit below.
        let old_ack = format!(
            "{{\"type\":\"ack\",\"id\":{},\"snapshot\":{}}}",
            quoted(string_field(&old_edit, "id")),
            old_editor.snapshot()
        );

        set_stamp(2);
        ts_activate(fixture.handle, std::ptr::null());
        enable_recent(fixture.handle);
        let mut editor = Editor::new("", 0);
        editor.type_known(fixture.handle, "dkssud");
        editor.apply(&result(ts_end_composition(fixture.handle)));
        let fresh_capture = wire(fixture.handle, r#"{"type":"capture"}"#);
        assert_status(&fresh_capture, "capture");
        assert_ne!(
            string_field(&old_capture, "id"),
            string_field(&fresh_capture, "id")
        );
        let stale_capture_ack = format!(
            "{{\"type\":\"capture_ack\",\"id\":{},\"stage\":\"word\",\"observation\":{{\"range\":{},\"text\":\"안녕\",\"selected\":{},\"marked\":null}}}}",
            quoted(string_field(&old_capture, "id")),
            range_json(0, 2),
            range_json(2, 0)
        );
        assert_status(&wire(fixture.handle, &stale_capture_ack), "rejected");
        assert_eq!(wire(fixture.handle, r#"{"type":"capture"}"#), fresh_capture);
        editor.settle_capture(fixture.handle);
        editor.cursor = 1;
        let fresh_edit = editor.prepare(fixture.handle, "cycle");
        assert_status(&fresh_edit, "edit");
        assert_ne!(
            string_field(&old_edit, "id"),
            string_field(&fresh_edit, "id")
        );
        editor.apply_recent(&fresh_edit);
        assert_eq!(
            editor.snapshot(),
            old_editor.snapshot(),
            "only receipt identity differs"
        );
        assert_status(&wire(fixture.handle, &old_ack), "rejected");
        assert_eq!(call_at(fixture.handle, 0, 'x', None, -1), "1");
        assert_status(&editor.ack(fixture.handle, &fresh_edit), "accepted");
        let cancel = editor.prepare(fixture.handle, "cancel");
        editor.apply_recent(&cancel);
        assert_status(&editor.ack(fixture.handle, &cancel), "accepted");
        assert_eq!(editor.text(), "안녕");
        assert!(editor.marked.is_none());
    }

    #[test]
    fn historical_receipts_fail_closed_without_native_success_or_learning() {
        for failure in ["missing", "wrong_id", "bad_postflight", "null_postflight"] {
            let (fixture, mut editor) = owned_word();
            let lexicon = fixture._dir.path().join("lexicon.json");
            let before = std::fs::read(&lexicon).ok();
            let edit = editor.prepare(fixture.handle, "open");
            assert_status(&edit, "edit");
            let request = match failure {
                "missing" => {
                    ts_discard(fixture.handle);
                    format!(
                        "{{\"type\":\"ack\",\"id\":{},\"snapshot\":null}}",
                        quoted(string_field(&edit, "id"))
                    )
                }
                "wrong_id" => format!(
                    "{{\"type\":\"ack\",\"id\":\"99999\",\"snapshot\":{}}}",
                    editor.snapshot()
                ),
                "bad_postflight" => format!(
                    "{{\"type\":\"ack\",\"id\":{},\"snapshot\":{}}}",
                    quoted(string_field(&edit, "id")),
                    editor.snapshot()
                ),
                _ => format!(
                    "{{\"type\":\"ack\",\"id\":{},\"snapshot\":null}}",
                    quoted(string_field(&edit, "id"))
                ),
            };
            assert_status(&wire(fixture.handle, &request), "rejected");
            assert_eq!(
                std::fs::read(&lexicon).ok(),
                before,
                "failed receipt cannot learn"
            );
            ts_discard(fixture.handle);
            editor.marked = None;
            assert_status(&editor.prepare(fixture.handle, "open"), "none");
        }
    }

    #[test]
    fn historical_selection_edges_changed_text_and_unknown_origin_refuse() {
        for failure in [
            "selection",
            "start",
            "after_delimiter",
            "changed",
            "foreign_mark",
        ] {
            let (fixture, mut editor) = owned_word();
            let start = "앞😀 ".encode_utf16().count();
            match failure {
                "start" => editor.cursor = start,
                "after_delimiter" => editor.cursor = start + 3,
                "changed" => editor.units[start] = '앗' as u16,
                "foreign_mark" => editor.marked = Some(start..start + 2),
                "selection" => editor.selected_length = 1,
                _ => {}
            }
            let snapshot = editor.snapshot();
            let before = editor.text();
            let reply = wire(
                fixture.handle,
                &format!("{{\"type\":\"prepare\",\"action\":\"open\",\"snapshot\":{snapshot}}}"),
            );
            assert!(!reply.contains("\"status\":\"edit\""), "{failure}: {reply}");
            assert_eq!(editor.text(), before);
        }
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("prefix ", 0);
        editor.type_unknown(fixture.handle, "dkssud ");
        assert_status(&wire(fixture.handle, r#"{"type":"capture"}"#), "none");
        editor.cursor -= 2;
        assert_status(&editor.prepare(fixture.handle, "open"), "none");
    }

    #[test]
    fn capture_requires_exact_actual_word_receipt_and_observed_host_boundary() {
        for failure in ["null", "text", "range", "mark", "id", "stage", "caret"] {
            let fixture = Fixture::new();
            enable_recent(fixture.handle);
            let mut editor = Editor::new("prefix ", 0);
            editor.type_known(fixture.handle, "dkssud");
            let (before, origin) = editor.before_window();
            let ordinary = call_at(fixture.handle, 1, ' ', Some(&before), origin);
            assert!(!editor.apply(&ordinary));
            let capture = wire(fixture.handle, r#"{"type":"capture"}"#);
            assert_status(&capture, "capture");
            assert_eq!(string_field(&capture, "stage"), "word");
            let id = if failure == "id" {
                "99999"
            } else {
                string_field(&capture, "id")
            };
            let stage = if failure == "stage" {
                "boundary"
            } else {
                "word"
            };
            let observation = if failure == "null" {
                "null".into()
            } else {
                format!(
                    "{{\"range\":{},\"text\":{},\"selected\":{},\"marked\":{}}}",
                    range_json(if failure == "range" { 8 } else { 7 }, 2),
                    quoted(if failure == "text" {
                        "안뇽"
                    } else {
                        "안녕"
                    }),
                    range_json(if failure == "caret" { 8 } else { 9 }, 0),
                    if failure == "mark" {
                        range_json(7, 2)
                    } else {
                        "null".into()
                    }
                )
            };
            let ack = format!(
                "{{\"type\":\"capture_ack\",\"id\":{},\"stage\":{},\"observation\":{observation}}}",
                quoted(id),
                quoted(stage)
            );
            assert_status(&wire(fixture.handle, &ack), "rejected");
            ts_discard(fixture.handle);
            editor.cursor = 8;
            assert_status(&editor.prepare(fixture.handle, "cycle"), "none");
        }

        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("", 0);
        editor.type_captured(fixture.handle, "dkssud ");
        let capture = wire(fixture.handle, r#"{"type":"capture"}"#);
        assert_eq!(string_field(&capture, "stage"), "boundary");
        let ack = format!(
            "{{\"type\":\"capture_ack\",\"id\":{},\"stage\":\"boundary\",\"observation\":null}}",
            quoted(string_field(&capture, "id"))
        );
        assert_status(&wire(fixture.handle, &ack), "rejected");
        editor.cursor = 1;
        assert_status(&editor.prepare(fixture.handle, "cycle"), "none");
    }

    #[test]
    fn invalid_snapshot_coordinates_and_bounds_never_authorize_an_editor_mutation() {
        for failure in [
            "negative",
            "overflow",
            "outside_document",
            "oversized",
            "wrong_type",
        ] {
            let (fixture, editor) = owned_word();
            let before = editor.text();
            let lexicon = fixture._dir.path().join("lexicon.json");
            let saved = std::fs::read(&lexicon).ok();
            let snapshot = match failure {
                "negative" => editor.snapshot().replace("\"start\":0", "\"start\":-1"),
                "overflow" => format!("{{\"document_length\":9223372036854775807,\"start\":9223372036854775807,\"text\":\"aa\",\"selected\":{},\"marked\":null}}", range_json(i64::MAX, 0)),
                "outside_document" => editor.snapshot().replace(&format!("\"document_length\":{}", editor.units.len()), "\"document_length\":1"),
                "wrong_type" => editor.snapshot().replace("\"start\":0", "\"start\":\"0\""),
                _ => format!("{{\"document_length\":4099,\"start\":0,\"text\":{},\"selected\":{},\"marked\":null}}", quoted(&"x".repeat(4099)), range_json(1, 0)),
            };
            let reply = wire(
                fixture.handle,
                &format!("{{\"type\":\"prepare\",\"action\":\"cycle\",\"snapshot\":{snapshot}}}"),
            );
            assert!(
                reply.contains("\"status\":\"rejected\"") || reply.contains("\"status\":\"error\""),
                "{failure}: {reply}"
            );
            assert_eq!(editor.text(), before);
            assert_eq!(std::fs::read(&lexicon).ok(), saved);
        }
    }

    #[test]
    fn secure_discard_of_ordinary_correction_does_not_finalize_or_persist_it() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("prefix ", 0);
        editor.type_known(fixture.handle, "dkssud");
        editor.press_known(fixture.handle, 3, '\0');
        let lexicon = fixture._dir.path().join("lexicon.json");
        let saved = std::fs::read(&lexicon).ok();
        let before = editor.text();
        ts_discard(fixture.handle);
        assert_eq!(editor.text(), before, "discard emits no native edit");
        assert_eq!(
            std::fs::read(&lexicon).ok(),
            saved,
            "discard does not finalize correction"
        );
        assert_eq!(result(ts_end_composition(fixture.handle)), "1");
        assert_status(&wire(fixture.handle, r#"{"type":"capture"}"#), "none");
        assert_eq!(std::fs::read(&lexicon).ok(), saved);
    }

    #[test]
    fn exact_wire_limit_and_unterminated_oversize_are_bounded() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let capture = r#"{"type":"capture"}"#;
        let exact = format!(
            "{}{capture}",
            " ".repeat(tacit_core::session::RECENT_WIRE_LIMIT - capture.len())
        );
        assert_status(&wire(fixture.handle, &exact), "none");
        let unterminated = vec![b' '; tacit_core::session::RECENT_WIRE_LIMIT + 1];
        assert_status(
            &result(ts_reconversion(
                fixture.handle,
                unterminated.as_ptr().cast(),
            )),
            "error",
        );
    }

    #[test]
    fn nonzero_document_origin_and_policy_aware_idle_gestures_use_the_same_exports() {
        let fixture = Fixture::new();
        let app = CString::new("Code.exe").unwrap();
        ts_activate(fixture.handle, app.as_ptr());
        enable_recent(fixture.handle);
        let mut editor = Editor::new("prefix ", 1 << 34);
        editor.type_captured(fixture.handle, "dkssud later ");
        editor.settle_capture(fixture.handle);
        editor.cursor = "prefix ".encode_utf16().count() + 1;
        let before = editor.text();
        let plain = editor.prepare(fixture.handle, "open");
        assert_status(&plain, "rejected");
        assert!(plain.contains("escape_to_app"));
        assert_eq!(editor.text(), before);
        let shifted = editor.prepare(fixture.handle, "cycle");
        editor.apply_recent(&shifted);
        assert_status(&editor.ack(fixture.handle, &shifted), "accepted");
        assert_eq!(editor.text(), "prefix dkssud later ");
        assert_eq!(editor.marked, Some(7..13));
        assert_eq!(editor.cursor, 13);
        let confirm = editor.prepare(fixture.handle, "confirm");
        editor.apply_recent(&confirm);
        assert_status(&editor.ack(fixture.handle, &confirm), "accepted");
        assert_eq!(editor.text(), "prefix dkssud later ");
    }

    #[test]
    fn historical_wire_rejects_malformed_null_utf8_oversize_and_unknown_fields() {
        for input in [
            Some(b"{".as_slice()),
            Some(br#"{"type":"capture","extra":true}"#.as_slice()),
            Some(br#"{"type":"unknown"}"#.as_slice()),
            Some(&[0xff]),
            None,
        ] {
            let (fixture, editor) = owned_word();
            let input = input.map(|bytes| CString::new(bytes).unwrap());
            let pointer = input.as_ref().map_or(std::ptr::null(), |s| s.as_ptr());
            assert_status(&result(ts_reconversion(fixture.handle, pointer)), "error");
            assert_status(&editor.prepare(fixture.handle, "open"), "none");
        }
        let (fixture, editor) = owned_word();
        assert_status(&wire(fixture.handle, &" ".repeat(64 * 1024 + 1)), "error");
        assert_status(&editor.prepare(fixture.handle, "open"), "none");
        assert_status(
            &wire(std::ptr::null_mut(), r#"{"type":"capture"}"#),
            "error",
        );
        assert_eq!(result(ts_end_composition(std::ptr::null_mut())), "0");
        ts_discard(std::ptr::null_mut());
    }

    #[test]
    fn end_composition_uses_saved_origin_and_discard_cannot_capture_or_learn() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("prefix ", 0);
        editor.type_known(fixture.handle, "dkssud");
        editor.apply(&result(ts_end_composition(fixture.handle)));
        assert_eq!(editor.text(), "prefix 안녕");
        editor.settle_capture(fixture.handle);
        editor.cursor -= 1;
        let open = editor.prepare(fixture.handle, "open");
        editor.apply_recent(&open);
        assert_status(&editor.ack(fixture.handle, &open), "accepted");
        let lexicon = fixture._dir.path().join("lexicon.json");
        let before = std::fs::read(&lexicon).ok();
        ts_discard(fixture.handle);
        assert_eq!(std::fs::read(&lexicon).ok(), before);
        assert_eq!(result(ts_end_composition(fixture.handle)), "1");
        assert_status(&wire(fixture.handle, r#"{"type":"capture"}"#), "none");
    }

    #[test]
    fn delayed_boundary_capture_accepts_moved_host_caret_before_first_cycle() {
        for cursor in [1, 2] {
            let fixture = Fixture::new();
            enable_recent(fixture.handle);
            let mut editor = Editor::new("", 0);
            editor.type_captured(fixture.handle, "dkssud");
            let (before, origin) = editor.before_window();
            let space = call_at(fixture.handle, 1, ' ', Some(&before), origin);
            assert!(!editor.apply(&space));
            let word = editor.settle_capture(fixture.handle).unwrap();
            assert_eq!(string_field(&word, "stage"), "word");
            editor.native_key(1, ' ');
            assert_eq!(editor.text(), "안녕 ");
            assert_eq!(editor.cursor, 3);
            assert_eq!(editor.selected_length, 0);
            assert!(editor.marked.is_none());

            // The host moves its real caret before acknowledging the pending boundary.
            editor.cursor = cursor;
            let capture = editor.settle_capture(fixture.handle).unwrap();
            assert_eq!(string_field(&capture, "stage"), "boundary");
            assert_eq!(editor.cursor, cursor);
            assert_eq!(editor.selected_length, 0);

            let cycle = editor.prepare(fixture.handle, "cycle");
            editor.apply_recent(&cycle);
            assert_status(&editor.ack(fixture.handle, &cycle), "accepted");
            assert_eq!(editor.text(), "dkssud ");
            assert_eq!(editor.marked, Some(0..6));
            assert_eq!(editor.cursor, 6);
        }
    }

    #[test]
    fn immediate_flip_capture_keeps_occurrence_but_uses_a_fresh_boundary_receipt() {
        let fixture = Fixture::new();
        enable_recent(fixture.handle);
        let mut editor = Editor::new("", 0);
        editor.type_captured(fixture.handle, "dkssud ");
        let committed = editor.settle_capture(fixture.handle).unwrap();
        let replay = format!(
            "{{\"type\":\"capture_ack\",\"id\":{},\"stage\":\"boundary\",\"observation\":null}}",
            quoted(string_field(&committed, "id"))
        );
        assert_status(&wire(fixture.handle, &replay), "rejected");
        editor.press_known(fixture.handle, 3, '\0');
        let flipped = editor.settle_capture(fixture.handle).unwrap();
        assert_eq!(
            string_field(&committed, "occurrence"),
            string_field(&flipped, "occurrence")
        );
        assert_ne!(string_field(&committed, "id"), string_field(&flipped, "id"));
        assert_eq!(string_field(&flipped, "stage"), "boundary");
        editor.cursor = 1;
        let open = editor.prepare(fixture.handle, "open");
        editor.apply_recent(&open);
        assert_status(&editor.ack(fixture.handle, &open), "accepted");
        assert_eq!(editor.text(), "안녕 ");
        assert_eq!(editor.marked, Some(0..2));
    }

    #[test]
    fn replay_rejects_unexpected_command_tags() {
        let mut editor = Editor::new("", 0);
        assert!(std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            editor.apply("0\u{1}Xunexpected")
        }))
        .is_err());
    }

    #[test]
    fn typing_dkssud_gives_korean_through_the_c_interface() {
        let fixture = Fixture::new();
        let mut editor = Editor::new("", 0);
        editor.type_known(fixture.handle, "dkssud");
        let out = editor.press_known(fixture.handle, 5, '\0');
        assert!(out.starts_with('1'), "{out:?}");
        assert_eq!(editor.text(), "안녕");
        assert_eq!(ts_paused(fixture.handle), 0);
    }

    #[test]
    fn reconversion_boundary_reopens_an_earlier_word_through_real_exports() {
        let fixture = Fixture::new();
        let prefix = "앞😀 ";
        let mut editor = Editor::new(prefix, 0);
        enable_recent(fixture.handle);
        editor.type_captured(fixture.handle, "dkssud ");
        assert_eq!(editor.text(), format!("{prefix}안녕 "));
        assert!(editor.marked.is_none());
        editor.type_captured(fixture.handle, "hello ");
        editor.settle_capture(fixture.handle);
        assert_eq!(editor.text(), format!("{prefix}안녕 hello "));
        assert!(editor.marked.is_none());

        // Move the real editor caret, not a fabricated before-caret string.
        let start = prefix.encode_utf16().count();
        editor.cursor = start + 1;
        // Idle cycle is the native Shift+Esc request, not an ordinary ts_key fallback.
        let reply = editor.prepare(fixture.handle, "cycle");
        assert_status(&reply, "edit");
        editor.apply_recent(&reply);
        assert_status(&editor.ack(fixture.handle, &reply), "accepted");

        let marked = start..start + "dkssud".encode_utf16().count();
        assert_eq!(
            editor.marked,
            Some(marked.clone()),
            "the replayed native mark must cover only the earlier word"
        );
        assert_eq!(
            String::from_utf16(&editor.units[marked.clone()]).unwrap(),
            "dkssud"
        );
        assert_eq!(
            editor.text(),
            format!("{prefix}dkssud hello "),
            "the length-changing correction must retain the exact suffix"
        );
        assert_eq!(
            editor.cursor, marked.end,
            "the caret must end before the retained delimiter, not after the suffix"
        );
    }

    #[test]
    fn confirmation_preserves_visible_korean_and_surrounding_text() {
        for (keys, shown) in [
            ("dustmqgot", "연습햇"),
            ("akfgkfRK", "말할까"),
            ("cmdWL", "cmdWL"),
            ("rmWL", "rmWL"),
            ("dmlWL", "dmlWL"),
            ("turnsRI", "turnsRI"),
            ("cmdWLr", "cmdWLr"),
            ("smfWLr", "smfWLr"),
            ("d", "d"),
            ("Tom's", "Tom's"),
            ("dkssud d", "안녕 ㅇ"),
            ("10cm", "10cm"),
            ("10fps", "10fps"),
            ("10sus", "10년"),
            ("k8s", "k8s"),
        ] {
            for (kind, ch, boundary) in [(1, ' ', " "), (5, '\0', "")] {
                for known_context in [true, false] {
                    let fixture = Fixture::new();
                    let mut editor = Editor::new("앞😀  뒤", 0);
                    editor.cursor = "앞😀 ".encode_utf16().count();
                    if known_context {
                        editor.type_known(fixture.handle, keys);
                    } else {
                        editor.type_unknown(fixture.handle, keys);
                    }
                    assert_eq!(editor.text(), format!("앞😀 {shown} 뒤"));
                    let reply = if known_context {
                        editor.press_known(fixture.handle, kind, ch)
                    } else {
                        editor.press_unknown(fixture.handle, kind, ch)
                    };
                    assert_eq!(reply.starts_with('1'), kind == 5);
                    assert_eq!(editor.text(), format!("앞😀 {shown}{boundary} 뒤"));
                    assert!(editor.marked.is_none());
                    assert_eq!(
                        editor.cursor,
                        format!("앞😀 {shown}{boundary}").encode_utf16().count()
                    );
                }
            }
        }
    }

    #[test]
    fn null_context_retains_composition_across_keystrokes() {
        let fixture = Fixture::new();
        let mut editor = Editor::new("", 0);
        editor.type_unknown(fixture.handle, "dkssudgktpdy");
        let out = editor.press_unknown(fixture.handle, 5, '\0');
        assert!(out.starts_with('1'), "{out:?}");
        assert_eq!(editor.text(), "안녕하세요");
    }

    #[test]
    fn losing_document_access_mid_composition_preserves_a_prefixed_word() {
        let fixture = Fixture::new();
        let mut editor = Editor::new("prefix ", 0);
        editor.press_known(fixture.handle, 0, 'd');
        for ch in "kssudgktpdy".chars() {
            editor.press_unknown(fixture.handle, 0, ch);
        }
        assert_eq!(editor.text(), "prefix 안녕하세요");

        let out = editor.press_known(fixture.handle, 5, '\0');
        assert!(out.starts_with('1'), "{out:?}");
        assert_eq!(editor.text(), "prefix 안녕하세요");
    }

    #[test]
    fn null_context_supports_delete_escape_enter_and_pause() {
        let fixture = Fixture::new();
        let mut editor = Editor::new("", 0);
        editor.type_unknown(fixture.handle, "dkssud");
        editor.press_unknown(fixture.handle, 2, '\0');
        assert_eq!(editor.text(), "안녀");

        editor.press_unknown(fixture.handle, 3, '\0');
        assert_eq!(editor.text(), "dkssu");
        editor.press_unknown(fixture.handle, 5, '\0');
        assert_eq!(editor.text(), "dkssu");

        editor.type_unknown(fixture.handle, "dkssud");
        let out = toggle_at(fixture.handle, None, -1);
        assert!(out.contains("\u{1}I안녕"), "{out:?}");
        editor.apply(&out);
        assert_eq!(editor.text(), "dkssu안녕");
        assert_eq!(ts_paused(fixture.handle), 1);

        let out = toggle_at(fixture.handle, None, -1);
        assert!(out.starts_with('1'), "{out:?}");
        editor.apply(&out);
        assert_eq!(ts_paused(fixture.handle), 0);
    }

    #[test]
    fn toggle_pause_uses_an_explicit_context_origin() {
        let fixture = Fixture::new();
        let mut editor = Editor::new("prefix ", 0);
        editor.type_known(fixture.handle, "dkssud");
        let before = editor.text();
        let out = toggle_at(fixture.handle, Some(&before), 0);
        assert!(out.contains("\u{1}I안녕"), "{out:?}");
        editor.apply(&out);
        assert_eq!(editor.text(), "prefix 안녕");
        assert_eq!(ts_paused(fixture.handle), 1);
    }

    #[test]
    fn known_empty_context_resets_a_nonempty_mark() {
        let fixture = Fixture::new();
        let fresh = Fixture::new();
        let mut editor = Editor::new("", 0);
        let first = editor.press_known(fixture.handle, 0, 'd');
        assert!(first.starts_with('1'), "{first:?}");
        assert!(
            editor.marked.is_some(),
            "reset must start with a nonempty mark"
        );
        let after_reset = call_at(fixture.handle, 0, 'k', Some(""), 0);
        let fresh_key = call_at(fresh.handle, 0, 'k', Some(""), 0);
        assert_eq!(after_reset, fresh_key);
    }

    #[test]
    fn null_context_composition_does_not_leak_between_handles() {
        let first = Fixture::new();
        let second = Fixture::new();
        let (mut a, mut b) = (Editor::new("", 0), Editor::new("", 0));
        for (left, right) in "dkssud".chars().zip("gksrnr".chars()) {
            a.press_unknown(first.handle, 0, left);
            b.press_unknown(second.handle, 0, right);
        }
        assert_eq!(a.text(), "안녕");
        assert_eq!(b.text(), "한국");
    }

    #[test]
    fn a_null_handle_is_ignored() {
        assert_eq!(call_at(std::ptr::null_mut(), 0, 'a', None, -1), "0");
        unsafe { ts_free(std::ptr::null_mut()) };
    }

    fn space_then_escape(
        prefix: &str,
        origin: usize,
        hide_active_context: bool,
    ) -> (String, String, String) {
        let fixture = Fixture::new();
        let mut editor = Editor::new(prefix, origin);
        if hide_active_context {
            editor.press_known(fixture.handle, 0, 'd');
            for ch in "kssud".chars() {
                editor.press_local(fixture.handle, 0, ch);
            }
        } else {
            editor.type_known(fixture.handle, "dkssud");
        }
        let space = if hide_active_context {
            editor.press_local(fixture.handle, 1, ' ')
        } else {
            editor.press_known(fixture.handle, 1, ' ')
        };
        assert_eq!(editor.text(), format!("{prefix}안녕 "));
        let escape = editor.press_known(fixture.handle, 3, '\0');
        (space, escape, editor.text())
    }

    #[test]
    fn known_origin_escape_corrects_only_the_word_and_space() {
        let (space, escape, text) = space_then_escape("prefix ", 0, false);
        assert!(space.starts_with('0'), "{space:?}");
        assert!(escape.contains("\u{1}B3"), "{escape:?}");
        assert_eq!(text, "prefix dkssud ");
    }

    #[test]
    fn first_known_then_active_none_with_known_origin_matches_full_context() {
        let full = space_then_escape("prefix ", 0, false);
        let recovered = space_then_escape("prefix ", 0, true);
        assert_eq!(recovered, full);
        assert!(recovered.1.contains("\u{1}B3"), "{:?}", recovered.1);
        assert_eq!(recovered.2, "prefix dkssud ");
    }

    #[test]
    fn non_bmp_prefix_is_preserved_during_escape_correction() {
        let (_, escape, text) = space_then_escape("📌 prefix ", 0, false);
        assert!(escape.contains("\u{1}B3"), "{escape:?}");
        assert_eq!(text, "📌 prefix dkssud ");
    }

    #[test]
    fn changing_document_window_origins_preserves_the_large_document_anchor() {
        let origin = usize::MAX >> 3;
        let fixture = Fixture::new();
        let mut editor = Editor::new(&"x".repeat(100), origin);
        let mut starts = Vec::new();
        for ch in "dkssud".chars() {
            starts.push(editor.before_window().1);
            editor.press_known(fixture.handle, 0, ch);
        }
        assert!(starts.windows(2).any(|pair| pair[0] != pair[1]));
        let space = editor.press_known(fixture.handle, 1, ' ');
        assert!(space.starts_with('0'), "{space:?}");
        let escape = editor.press_known(fixture.handle, 3, '\0');
        assert!(escape.contains("\u{1}B3"), "{escape:?}");
        assert_eq!(editor.text(), format!("{}dkssud ", "x".repeat(100)));
    }

    #[test]
    fn identical_suffix_at_a_different_caret_does_not_correct() {
        let fixture = Fixture::new();
        let mut editor = Editor::new("prefix ", 0);
        editor.type_known(fixture.handle, "dkssud");
        editor.press_known(fixture.handle, 1, ' ');
        editor.append_external("gap 안녕 ");
        let before = editor.text();
        let out = editor.press_known(fixture.handle, 3, '\0');
        assert!(!out.contains("\u{1}B"), "{out:?}");
        assert_eq!(editor.text(), before);
    }

    #[test]
    fn changed_commit_text_or_boundary_does_not_correct() {
        for change_boundary in [false, true] {
            let fixture = Fixture::new();
            let mut editor = Editor::new("prefix ", 0);
            editor.type_known(fixture.handle, "dkssud");
            editor.press_known(fixture.handle, 1, ' ');
            let end = editor.cursor;
            if change_boundary {
                editor.units[end - 1] = '!' as u16;
            } else {
                let previous = editor.units[end - 2];
                editor.units[end - 2] = if previous == '녕' as u16 {
                    '뇽' as u16
                } else {
                    '녕' as u16
                };
            }
            let before = editor.text();
            let out = editor.press_known(fixture.handle, 3, '\0');
            assert!(!out.contains("\u{1}B"), "{out:?}");
            assert_eq!(editor.text(), before);
        }
    }

    #[test]
    fn unknown_commit_origin_cannot_be_recovered_from_a_matching_suffix() {
        let fixture = Fixture::new();
        let mut editor = Editor::new("prefix ", 0);
        editor.press_known(fixture.handle, 0, 'd');
        for ch in "kssud".chars() {
            editor.press_unlocated_context(fixture.handle, 0, ch);
        }
        let space = editor.press_unlocated_context(fixture.handle, 1, ' ');
        assert!(space.starts_with('0'), "{space:?}");
        let committed = editor.text();
        assert_eq!(committed, "prefix 안녕 ");

        let escape = editor.press_known(fixture.handle, 3, '\0');
        assert!(!escape.contains("\u{1}B"), "{escape:?}");
        assert_eq!(editor.text(), committed);
    }

    #[test]
    fn activating_picks_up_changed_settings_with_deterministic_timestamps() {
        let dir = TempDir::new();
        let settings = dir.path().join("settings.json");
        std::fs::write(
            &settings,
            br#"{"languages":["en","ko"],"returnConfirmsOnly":true}"#,
        )
        .unwrap();
        let file = std::fs::OpenOptions::new()
            .write(true)
            .open(&settings)
            .unwrap();
        file.set_modified(SystemTime::UNIX_EPOCH).unwrap();
        drop(file);
        let fixture = Fixture::from_dir(dir);
        let confirms = |fixture: &Fixture| {
            ts_activate(fixture.handle, std::ptr::null());
            let mut editor = Editor::new("", 0);
            editor.type_known(fixture.handle, "hello");
            editor.press_known(fixture.handle, 5, '\0').starts_with('1')
        };
        assert!(confirms(&fixture));

        std::fs::write(
            &settings,
            br#"{"languages":["en","ko"],"returnConfirmsOnly":false}"#,
        )
        .unwrap();
        let file = std::fs::OpenOptions::new()
            .write(true)
            .open(&settings)
            .unwrap();
        file.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(2))
            .unwrap();
        assert!(!confirms(&fixture));
    }
}
