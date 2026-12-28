//! JNI surface of the Android input method: a handful of functions, no logic. The Java side
//! (`Native.java`) passes keys, the text before the caret, and its absolute start when known,
//! and applies the commands returned.

pub use tacit_core::session::bridge as ime;

use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::Mutex;

use jni::objects::{JClass, JString};
use jni::sys::{jint, jlong, jstring};
use jni::JNIEnv;

use ime::Ime;

/// Android keeps its own suggestions and uses the English/Korean keyboard.
pub fn new_ime(dir: &std::path::Path) -> Ime {
    let engine = tacit_core::make_engine(
        Some(dir.join("lexicon.json")),
        &tacit_core::Languages::legacy(false),
    );
    let settings = tacit_core::Settings::load(Some(&dir.join("settings.json")));
    let policies = tacit_core::AppPolicies::load(Some(&dir.join("apps.json")));
    Ime::with_session(tacit_core::InputSession::new(
        engine,
        policies,
        settings.return_confirms_only,
    ))
}

fn text(env: &mut JNIEnv, s: &JString) -> String {
    env.get_string(s).map(String::from).unwrap_or_default()
}

/// Some editors cap even an explicitly enlarged request. Only extend a nonempty
/// suffix of the current owned mark, never a mismatched or empty document read.
fn with_context(
    ime: &mut Ime,
    before: &str,
    start: jint,
    f: impl FnOnce(&mut Ime, &str, Option<usize>) -> String,
) -> String {
    let origin = before_start(start);
    let mark = ime.composing_text();
    if !before.is_empty() && before.len() < mark.len() && mark.ends_with(before) {
        let missing = mark[..mark.len() - before.len()].encode_utf16().count();
        if origin.is_none_or(|start| start >= missing) {
            let owned = mark.to_owned();
            return f(ime, &owned, origin.map(|start| start - missing));
        }
    }
    f(ime, before, origin)
}

/// Runs `f` on the instance behind `handle`; a panic must not unwind into the JVM.
fn with<R>(handle: jlong, fallback: R, f: impl FnOnce(&mut Ime) -> R) -> R {
    // SAFETY: `handle` comes from `nativeCreate` and is used until `nativeDestroy`.
    let ime = unsafe { &*(handle as *const Mutex<Ime>) };
    catch_unwind(AssertUnwindSafe(|| {
        let mut ime = ime.lock().unwrap_or_else(|e| e.into_inner());
        f(&mut ime)
    }))
    .unwrap_or(fallback)
}

fn reply(env: &JNIEnv, s: &str) -> jstring {
    env.new_string(s)
        .map_or(std::ptr::null_mut(), |s| s.into_raw())
}

/// `before_start` is the UTF-16 offset of `before` in the editor, or negative when unknown.
fn before_start(start: jint) -> Option<usize> {
    usize::try_from(start).ok()
}

fn service_key(ime: &mut Ime, kind: jint, ch: char, before: &str, start: jint) -> String {
    with_context(ime, before, start, |ime, before, start| {
        ime.key(kind, ch, Some(before), start)
    })
}

fn service_cycle_mode(ime: &mut Ime, before: &str, start: jint) -> String {
    with_context(ime, before, start, |ime, before, start| {
        ime.cycle_mode(Some(before), start)
    })
}

fn service_choose_reading(ime: &mut Ime, index: jint, before: &str, start: jint) -> String {
    with_context(ime, before, start, |ime, before, start| {
        ime.choose_reading(index.max(0) as usize, Some(before), start)
    })
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeCreate(
    mut env: JNIEnv,
    _: JClass,
    dir: JString,
) -> jlong {
    let dir = PathBuf::from(text(&mut env, &dir));
    let ime = catch_unwind(|| new_ime(&dir));
    ime.map_or(0, |ime| Box::into_raw(Box::new(Mutex::new(ime))) as jlong)
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeDestroy(
    _: JNIEnv,
    _: JClass,
    handle: jlong,
) {
    if handle != 0 {
        // SAFETY: the handle is not used after this call.
        drop(unsafe { Box::from_raw(handle as *mut Mutex<Ime>) });
    }
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeActivate(
    mut env: JNIEnv,
    _: JClass,
    handle: jlong,
    package: JString,
) {
    let package = text(&mut env, &package);
    with(handle, (), |ime| ime.activate(&package));
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeKey(
    mut env: JNIEnv,
    _: JClass,
    handle: jlong,
    kind: jint,
    ch: jint,
    before: JString,
    before_start: jint,
) -> jstring {
    let before = text(&mut env, &before);
    let ch = char::from_u32(ch as u32).unwrap_or('\0');
    let out = with(handle, "0".to_string(), |ime| {
        service_key(ime, kind, ch, &before, before_start)
    });
    reply(&env, &out)
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeReset(
    _: JNIEnv,
    _: JClass,
    handle: jlong,
) {
    with(handle, (), |ime| ime.reset());
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeCycleMode(
    mut env: JNIEnv,
    _: JClass,
    handle: jlong,
    before: JString,
    before_start: jint,
) -> jstring {
    let before = text(&mut env, &before);
    let out = with(handle, "0".to_string(), |ime| {
        service_cycle_mode(ime, &before, before_start)
    });
    reply(&env, &out)
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeMode(
    _: JNIEnv,
    _: JClass,
    handle: jlong,
) -> jint {
    with(handle, ime::MODE_AUTO, |ime| ime.mode())
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeReadings(
    env: JNIEnv,
    _: JClass,
    handle: jlong,
) -> jstring {
    let out = with(handle, String::new(), |ime| ime.readings());
    reply(&env, &out)
}

#[no_mangle]
pub extern "system" fn Java_io_github_iamallyouneed_tacit_Native_nativeChooseReading(
    mut env: JNIEnv,
    _: JClass,
    handle: jlong,
    index: jint,
    before: JString,
    before_start: jint,
) -> jstring {
    let before = text(&mut env, &before);
    let out = with(handle, "0".to_string(), |ime| {
        service_choose_reading(ime, index, &before, before_start)
    });
    reply(&env, &out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ime::{CYCLE, LETTER, MODE_KOREAN, PRINTABLE};

    const BEFORE_CARET: usize = 64;

    struct Editor {
        ime: Ime,
        /// Text before the caret (BMP only here, so chars are UTF-16 units).
        text: Vec<char>,
        composing: usize,
        /// Whether `getSurroundingText` reports the absolute offset.
        offset: bool,
        /// An editor that caps how much text before the caret it returns.
        limit: Option<usize>,
    }

    impl Editor {
        fn new(tag: &str) -> Self {
            Self::configured(tag, true, None)
        }

        fn limited(tag: &str, limit: usize) -> Self {
            Self::configured(tag, false, Some(limit))
        }

        fn configured(tag: &str, offset: bool, limit: Option<usize>) -> Self {
            let dir = std::env::temp_dir()
                .join(format!("ts-android-clipped-{tag}-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let mut ime = new_ime(&dir);
            ime.activate("com.example.notes");
            Self {
                ime,
                text: Vec::new(),
                composing: 0,
                offset,
                limit,
            }
        }

        /// What `TacitIme.before(InputConnection)` sends, with the request grown to the owned
        /// composition length and the actual start passed only when the editor reports it.
        fn before(&self) -> (String, i32) {
            let request = BEFORE_CARET.max(self.composing);
            let window = self.limit.map_or(request, |limit| limit.min(request));
            let start = self.text.len().saturating_sub(window);
            let before: String = self.text[start..].iter().collect();
            (before, if self.offset { start as i32 } else { -1 })
        }

        fn apply(&mut self, reply: &str) -> bool {
            let mut parts = reply.split('\u{1}');
            let consumed = parts.next() == Some("1");
            for op in parts {
                let (tag, rest) = op.split_at(1);
                match tag {
                    "M" | "I" => {
                        self.text.truncate(self.text.len() - self.composing);
                        self.text.extend(rest.chars());
                        self.composing = if tag == "M" { rest.chars().count() } else { 0 };
                    }
                    "B" => {
                        let n: usize = rest.parse().unwrap();
                        self.text.truncate(self.text.len() - n);
                    }
                    other => panic!("unknown command {other}"),
                }
            }
            consumed
        }

        fn press(&mut self, kind: i32, ch: char) {
            let (before, start) = self.before();
            let reply = service_key(&mut self.ime, kind, ch, &before, start);
            if !self.apply(&reply) {
                match kind {
                    LETTER | PRINTABLE => self.text.push(ch),
                    _ => {}
                }
            }
        }

        fn type_str(&mut self, s: &str) {
            for ch in s.chars() {
                let kind = if ch.is_ascii_alphabetic() {
                    LETTER
                } else {
                    PRINTABLE
                };
                self.press(kind, ch);
            }
        }

        fn cycle_mode(&mut self) -> String {
            let (before, start) = self.before();
            let reply = service_cycle_mode(&mut self.ime, &before, start);
            self.apply(&reply);
            reply
        }

        fn choose_reading(&mut self, index: i32) -> String {
            let (before, start) = self.before();
            let reply = service_choose_reading(&mut self.ime, index, &before, start);
            self.apply(&reply);
            reply
        }

        fn full(&self) -> String {
            self.text.iter().collect()
        }
    }

    fn long_prefix() -> String {
        "메모 ".repeat(24)
    }

    fn with_prefix(tag: &str) -> (Editor, String) {
        let prefix = long_prefix();
        assert!(prefix.encode_utf16().count() > BEFORE_CARET);
        let mut e = Editor::new(tag);
        e.text.extend(prefix.chars());
        (e, prefix)
    }

    #[test]
    fn exact_window_shift_escape_cycles_the_committed_word() {
        let prefix = "가".repeat(58);
        let mut e = Editor::new("exact");
        e.text.extend(prefix.chars());
        e.type_str("hello ");
        assert_eq!(e.text.len(), BEFORE_CARET);
        e.press(CYCLE, '\0');
        assert_eq!(e.full(), format!("{prefix}ㅗ디ㅣㅐ "));
    }

    #[test]
    fn limited_editor_preserves_dk_composition_without_a_fake_origin() {
        let prefix = "메모 ".repeat(11);
        assert!(prefix.encode_utf16().count() > 32);
        let mut e = Editor::limited("limited", 32);
        e.text.extend(prefix.chars());
        e.type_str("dk");
        assert_eq!(e.composing, 1);
        assert_eq!(e.full(), format!("{prefix}아"));
        e.press(PRINTABLE, ' ');
        assert_eq!(e.full(), format!("{prefix}아 "));
    }

    #[test]
    fn long_composition_grows_the_window_and_survives_a_short_suffix() {
        let word = "hello".repeat(13);
        assert_eq!(word.encode_utf16().count(), 65);
        let mut e = Editor::new("long");
        e.type_str(&word);
        assert_eq!(e.composing, 65);
        e.press(PRINTABLE, ' ');
        assert_eq!(e.full(), format!("{word} "));

        let mut e = Editor::limited("long-short", 32);
        e.type_str(&word);
        assert_eq!(e.composing, 65);
        e.press(PRINTABLE, ' ');
        assert_eq!(e.full(), format!("{word} "));
    }

    #[test]
    fn clipped_before_windows_have_unknown_document_start() {
        assert_eq!(before_start(-1), None);
        assert_eq!(before_start(17), Some(17));
        let (e, prefix) = with_prefix("window");
        let (before, start) = e.before();
        assert_eq!(before.encode_utf16().count(), BEFORE_CARET);
        assert_eq!(start as usize, prefix.encode_utf16().count() - BEFORE_CARET);
        let mut e = Editor::limited("unknown-window", 32);
        e.text.extend(prefix.chars());
        let (before, start) = e.before();
        assert_eq!(before.encode_utf16().count(), 32);
        assert_eq!(start, -1);
    }

    #[test]
    fn clipped_key_preserves_composition_and_commit() {
        let (mut e, prefix) = with_prefix("key");
        e.type_str("dkssud ");
        assert_eq!(e.full(), format!("{prefix}안녕 "));
    }

    #[test]
    fn clipped_key_preserves_context_across_words() {
        let (mut e, prefix) = with_prefix("context");
        e.type_str("hello dkssud ");
        assert_eq!(e.full(), format!("{prefix}hello 안녕 "));
    }

    #[test]
    fn clipped_key_preserves_word_reading_cycle() {
        let (mut e, prefix) = with_prefix("reading-cycle");
        e.type_str("hello");
        e.press(CYCLE, '\0');
        e.press(PRINTABLE, ' ');
        assert_eq!(e.full(), format!("{prefix}ㅗ디ㅣㅐ "));
    }

    #[test]
    fn clipped_cycle_mode_commits_the_word_in_progress() {
        let (mut e, prefix) = with_prefix("mode");
        e.type_str("dkssud");
        let reply = e.cycle_mode();
        assert!(reply.contains("\u{1}I안녕"), "{reply}");
        assert_eq!(e.ime.mode(), MODE_KOREAN);
        assert_eq!(e.full(), format!("{prefix}안녕"));
        assert_eq!(e.composing, 0);
    }

    #[test]
    fn clipped_choose_reading_changes_the_word_in_progress() {
        let (mut e, prefix) = with_prefix("choose");
        e.type_str("hello");
        let reply = e.choose_reading(1);
        assert!(reply.starts_with('1'), "{reply}");
        e.press(PRINTABLE, ' ');
        assert_eq!(e.full(), format!("{prefix}ㅗ디ㅣㅐ "));
    }
}
