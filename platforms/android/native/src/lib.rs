//! JNI surface of the Android input method: a handful of functions, no logic. The Java side
//! (`Native.java`) passes keys and the text before the caret, and applies the commands returned.

pub use tacit_core::session::bridge as ime;

use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::Mutex;

use jni::objects::{JClass, JString};
use jni::sys::{jint, jlong, jstring};
use jni::JNIEnv;

use ime::Ime;

/// `TacitIme.before` asks the editor for at most this many UTF-16 units before the caret.
const BEFORE_CARET: usize = 64;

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

/// The bounded look-behind reaches the field start only when it is shorter than the requested
/// window. A full window may be a clipped suffix whose absolute document start is unknown.
fn before_start(before: &str) -> Option<usize> {
    (before.encode_utf16().count() < BEFORE_CARET).then_some(0)
}

fn service_key(ime: &mut Ime, kind: jint, ch: char, before: &str) -> String {
    ime.key(kind, ch, Some(before), before_start(before))
}

fn service_cycle_mode(ime: &mut Ime, before: &str) -> String {
    ime.cycle_mode(Some(before), before_start(before))
}

fn service_choose_reading(ime: &mut Ime, index: jint, before: &str) -> String {
    ime.choose_reading(index.max(0) as usize, Some(before), before_start(before))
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
) -> jstring {
    let before = text(&mut env, &before);
    let ch = char::from_u32(ch as u32).unwrap_or('\0');
    let out = with(handle, "0".to_string(), |ime| {
        service_key(ime, kind, ch, &before)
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
) -> jstring {
    let before = text(&mut env, &before);
    let out = with(handle, "0".to_string(), |ime| {
        service_cycle_mode(ime, &before)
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
) -> jstring {
    let before = text(&mut env, &before);
    let out = with(handle, "0".to_string(), |ime| {
        service_choose_reading(ime, index, &before)
    });
    reply(&env, &out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use ime::{CYCLE, LETTER, MODE_KOREAN, PRINTABLE};

    struct Editor {
        ime: Ime,
        /// Text before the caret (BMP only here, so chars are UTF-16 units).
        text: Vec<char>,
        composing: usize,
    }

    impl Editor {
        fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir()
                .join(format!("ts-android-clipped-{tag}-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let mut ime = new_ime(&dir);
            ime.activate("com.example.notes");
            Self {
                ime,
                text: Vec::new(),
                composing: 0,
            }
        }

        /// What `TacitIme.before(InputConnection)` sends after `getTextBeforeCursor(64, 0)`.
        fn before(&self) -> String {
            let start = self.text.len().saturating_sub(BEFORE_CARET);
            self.text[start..].iter().collect()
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
            let before = self.before();
            let reply = service_key(&mut self.ime, kind, ch, &before);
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
            let before = self.before();
            let reply = service_cycle_mode(&mut self.ime, &before);
            self.apply(&reply);
            reply
        }

        fn choose_reading(&mut self, index: i32) -> String {
            let before = self.before();
            let reply = service_choose_reading(&mut self.ime, index, &before);
            self.apply(&reply);
            reply
        }

        fn full(&self) -> String {
            self.text.iter().collect()
        }
    }

    fn long_prefix() -> String {
        let prefix = "메모 ".repeat(24);
        assert!(prefix.encode_utf16().count() > BEFORE_CARET);
        prefix
    }

    #[test]
    fn clipped_before_windows_have_unknown_document_start() {
        assert_eq!(before_start(""), Some(0));
        assert_eq!(before_start(&"a".repeat(BEFORE_CARET - 1)), Some(0));
        assert_eq!(before_start(&"a".repeat(BEFORE_CARET)), None);
        assert_eq!(before_start(&"💡".repeat(BEFORE_CARET / 2 - 1)), Some(0));
        assert_eq!(before_start(&"💡".repeat(BEFORE_CARET / 2)), None);
    }

    #[test]
    fn clipped_key_preserves_composition_and_commit() {
        let mut e = Editor::new("key");
        let prefix = long_prefix();
        e.text.extend(prefix.chars());
        e.type_str("dkssud ");
        assert_eq!(e.full(), format!("{prefix}안녕 "));
    }

    #[test]
    fn clipped_key_preserves_context_across_words() {
        let mut e = Editor::new("context");
        let prefix = long_prefix();
        e.text.extend(prefix.chars());
        e.type_str("hello dkssud ");
        assert_eq!(e.full(), format!("{prefix}hello 안녕 "));
    }

    #[test]
    fn clipped_key_preserves_word_reading_cycle() {
        let mut e = Editor::new("reading-cycle");
        let prefix = long_prefix();
        e.text.extend(prefix.chars());
        e.type_str("hello");
        e.press(CYCLE, '\0');
        e.press(PRINTABLE, ' ');
        assert_eq!(e.full(), format!("{prefix}ㅗ디ㅣㅐ "));
    }

    #[test]
    fn clipped_cycle_mode_commits_the_word_in_progress() {
        let mut e = Editor::new("mode");
        let prefix = long_prefix();
        e.text.extend(prefix.chars());
        e.type_str("dkssud");
        let reply = e.cycle_mode();
        assert!(reply.contains("\u{1}I안녕"), "{reply}");
        assert_eq!(e.ime.mode(), MODE_KOREAN);
        assert_eq!(e.full(), format!("{prefix}안녕"));
        assert_eq!(e.composing, 0);
    }

    #[test]
    fn clipped_choose_reading_changes_the_word_in_progress() {
        let mut e = Editor::new("choose");
        let prefix = long_prefix();
        e.text.extend(prefix.chars());
        e.type_str("hello");
        let reply = e.choose_reading(1);
        assert!(reply.starts_with('1'), "{reply}");
        e.press(PRINTABLE, ' ');
        assert_eq!(e.full(), format!("{prefix}ㅗ디ㅣㅐ "));
    }
}
