# Tacit Architecture & Design Principles

Tacit is strictly architected into an OS-agnostic core written in pure Rust (`crates/core`) and native platform adapter layers (`platforms/`) that integrate with each operating system's native input method framework.

[한국어](../ko/architecture.md) · [English Docs Index](README.md)

---

## 1. System Overview

```mermaid
flowchart TD
    subgraph Platforms [Platform Adapters]
        WIN[Windows TSF<br/>x64/x86 COM DLL]
        AND[Android IME<br/>JNI + Java Service]
        MAC[macOS<br/>InputMethodKit]
        LNX[Linux<br/>IBus Engine]
    end

    subgraph Core [crates/core (OS-Agnostic Rust Core)]
        subgraph SessionLayer [Session Layer: session/]
            SESSION[InputSession State Machine]
            WORD[Word Composition Buffer<br/>WordState]
            FLIP[Post-Commit Flip<br/>session/flip.rs]
            JP_SESSION[Japanese Conversion<br/>session/japanese.rs]
        end

        subgraph DecideLayer [Decide Layer: decide/]
            LEARN[User Correction Memory<br/>LearningEngine]
            MIXED[English+Particle Splitter<br/>SplittingEngine]
            ENGINE[Score-based Decision Engine<br/>HeuristicEngine]
            KANJI[Kanji Dictionary Engine<br/>KanjiDictionary / IPADIC]
        end

        subgraph LangLayer [Language Module Layer: lang/]
            REG[Language Registry]
            EN[English Model<br/>Trigrams + Vocabulary]
            KO[Korean Model<br/>2-Set Automata + Syllable Trigrams]
            JA[Japanese Model<br/>Romaji-to-Kana + Kana Trigrams]
            PACK[Language Pack Loader<br/>mmap-based Zero Copy]
        end

        subgraph StoreLayer [Store Layer: store/]
            POLICY[Settings & AppPolicy]
            HIST[Word Frequency History]
        end
    end

    Platforms -->|Key Events + TextClient Context| SESSION
    SESSION -->|Evaluate Word| LEARN
    LEARN --> MIXED
    MIXED --> ENGINE
    ENGINE --> REG
    REG --> EN & KO & JA
    PACK --> EN & KO & JA
    JP_SESSION --> KANJI
    SESSION -->|Text Edit Commands (Insert/Replace)| Platforms
```

---

## 2. Input Session State Machine (`session/`)

When a user begins typing, the platform adapter maps native OS keystrokes to abstract `session::Key` events and delegates them to `session::InputSession`.

### State Lifecycle
1. **Composing (In-Progress Typing)**:
   - Alphanumeric keystrokes accumulate in `WordState`.
   - On each keypress, the `decide` engine evaluates the token and generates a dotted underline (preview string) indicating the currently predicted language.
2. **Commit (Word Boundaries)**:
   - Delimiters such as `Space`, newline (`Enter`), or punctuation marks (`.`, `,`, `?`, `!`) trigger commitment.
   - The decided text is committed to the application, and the committed token is kept in the post-commit flip state (`session/flip.rs`) so a following `Esc` can undo or re-convert it.
3. **Esc Cycling**:
   - Pressing `Esc` during composition cycles through candidate readings:
     $$\text{English} \longrightarrow \text{English + Particle} \longrightarrow \text{Korean} \longrightarrow \text{Japanese (if enabled)}$$
   - Immediately after commitment (when the caret is right behind the committed word), pressing `Esc` replaces the word in the target application with the next candidate reading.
4. **Dynamic Learning**:
   - If the user corrects the same word twice with `Esc`, `LearningEngine` records this mapping in `lexicon.json`, prioritizing this decision for all future keystrokes.

---

### Native Cycle Gesture (macOS)

macOS maps **hold left Shift for at least 300 ms, then tap right Shift** to the existing core `Key::Cycle`; Windows and Linux retain `Shift + Esc`. From an observed all-modifiers-up baseline, keep left Shift held: every fresh right Shift **down** at or after 300 ms cycles immediately. Release right Shift before pressing it again; holding it does not repeat. There is no total left-hold limit. Holding left Shift alone only establishes an internal readiness candidate: it starts no timer or HUD and causes no document reads or edits. An early right tap does not cycle, but its press/release is tracked so a later fresh right down can work during the same left hold; keeping an early right press held past 300 ms does not trigger anything. Left release ends readiness only, leaving any owned mark open; release both Shifts before plain `Enter` confirmation or `Esc` cancellation.

- **Native event grammar:** Each controller uses one canonical finite-state grammar of public IMK `flagsChanged` observations: left/right Shift `keyCode` values (`56`/`60`) plus aggregate Shift from `deviceIndependentFlagsMask`. Device-dependent low bits are ignored because actual IMK delivery strips them. After activation or interruption, an actual chronological all-modifiers-up observation (`flagsChanged` or unmodified `keyDown`) is required; no initial or synthetic state is assumed. Ordinary unmodified typing naturally supplies this baseline. Same-field ordinary composition settlement retains an already observed all-up baseline, allowing the first gesture after mouse relocation inside an earlier word. A settlement callback never rearms an active or blocked gesture. Chronological navigation keys (arrows, Home/End and Page Up/Down) carrying only Function/NumericPad event metadata also preserve an already observed idle baseline. They never establish a missing baseline or revive an interrupted gesture; an observed Fn press, genuinely modified navigation, non-navigation Fn keys and invalid/replayed timestamps still cancel readiness. The sequence starts with code `56` and aggregate Shift on, then alternates code `60` right-down/right-up observations while aggregate Shift stays on. The known phase distinguishes each right press from its release; only a right down at least 300 ms after left down requests cycling. Left release ends readiness; if right is still held, recognition remains blocked until an all-up observation. Right-first input, unrelated keys/modifiers or invalid transitions block recognition until another observed all-up baseline. Finite, nonnegative, strictly increasing timestamps are required; no total hold timeout is imposed.
- **Session and security:** Dispatch retains controller-generation/owner checks and secure-input guards, and is cancelled across lifecycle changes or reentrant edits. Modifier events always pass through to the app. Ordinary modifier presses/releases do not settle composition or historical transactions; only an eligible right down requests cycling through the existing validated paths. Each request rechecks the current generation, owner and secure-input conditions. Uppercase letters, symbols and ordinary shortcuts retain their normal handling. While applying a native edit, modifier events advance the timestamp watermark without dispatch and invalidate the baseline, even on all-up observations. Idle cycling uses an eligible interior or word-end historical word when available; otherwise the unchanged guarded adjacent post-commit cycle still applies.
- **Host shortcut:** On macOS, `Shift + Esc` invokes the existing guarded confirmation for ordinary or historical composition, then invalidates history and always passes the shortcut to the app (`false`), even if historical confirmation fails. A shortcut reentered from an in-flight native edit still passes through immediately, but coalesces guarded confirmation after that edit's acknowledgement instead of invalidating its pending receipt. Pre-edit same-session history invalidation rejects the old proposal before any edit. It never cycles or cancels and makes no compensating edit. Plain `Esc` policy is unchanged, including historical `Esc` cancellation and `Enter` confirmation.
- **Delivery limits:** Keyboard remapping, Sticky Keys or other accessibility features may hide or alter the ordered left/right-code and aggregate-Shift observations, preventing recognition. This validates the observed grammar, not physical keys; identical observations caused by forged or lost events cannot be distinguished. The gesture itself requires no global key-state polling, global hook, new Accessibility permission, user setting or dependency; the optional AX read source below has a separate permission boundary.

### Recent Committed-Word Reconversion (macOS)

This is separate from the adjacent post-commit flip. The macOS adapter explicitly enables a bounded, same-session history of recent whole words typed through Tacit: English, Korean, and supported English+Korean mixed readings. Other callers leave it disabled; there is no new user setting. Pasted, preexisting or changed arbitrary words, completions and split fragments are not eligible. Japanese historical reconversion is excluded; ordinary Japanese and other-platform behavior are unchanged.

- **Original-input provenance:** The core retains the original case-preserving character input, exact committed word and document range, token boundaries, and original visible learning baseline. Native readback must acknowledge the committed word; a delimiter passed through to the host is acknowledged separately at the next event. After a successful word receipt, a delayed non-flip boundary receipt may observe a collapsed caret relocated within the exact witnessed word-plus-delimiter range, at a UTF-16 scalar boundary. The adapter binds that proof to the capture and session/revisions, repeats exact public range/text/selection/mark reads, and forwards the actual selection unchanged. Initial word receipts and immediate-flip receipts still require the exact insertion-end caret. Emitting an insertion command alone does not establish ownership. Equal words remain distinct occurrences.
- **Prepare → apply → acknowledge:** With an empty selection and a caret inside an unchanged owned word or exactly at its end (before the delimiter or at document end), the core prepares a word-only ranged edit. The adapter rechecks document access, text, boundaries and selection; before opening it also refuses foreign marks. After issuing its own exact ranged mark, it verifies replacement text, caret, length change and bounded outside text before attaching the known controller-owned logical mark to the strict core acknowledgement. Active ownership is bound to the controller generation and revalidated before every operation, without trusting the proxy's marked-range echo. Final insertion still requires an observed absent mark. Metadata-only host-mark dishonesty with otherwise identical observations is not distinguishable through IMK and is outside the guarantee. Confirm/cancel likewise replace only that word, never reconstructing its delimiter or later text. Only an acknowledged changed confirmation settles correction learning, once per transaction, using the retained visible baseline; opening, cycling, cancellation and failure do not learn or increase autocomplete counts.
- **Native contract and coordinates:** Historical edits require a client conforming to documented public InputMethodKit document-access, text-read and ranged-mark/replacement semantics. Ranges use checked, stable document-relative UTF-16 coordinates and the actual origin returned by native reads; marked-text selection is string-relative. Unknown origins, clipped reads, foreign marks or failed validation refuse historical editing without disabling ordinary typing. Preflight refusal makes no edit; an unverifiable postflight result stops settlement and invalidates history without speculative rollback. Public IMK supplies neither a universal revision stream nor atomic compare-and-apply. Invisible same-text external replacements and contract-violating clients are outside the guarantee; bounded readback is not a whole-document audit.
- **Gestures and caret:** Idle `Esc` opens where app policy permits; an eligible right Shift down after holding left Shift for at least 300 ms also requests opening. Opening advances to the next distinct supported reading and marks only the word. While open, each fresh eligible right down cycles after the preceding right release, with left still held. Releasing left only ends readiness and leaves the owned mark open. After releasing both Shifts, plain `Enter` confirms and plain `Esc` cancels, restoring the exact pre-open word. Confirm and cancel leave the caret at the resulting word end, **before the existing delimiter and suffix**, not at the original interior offset. Other non-modifier keys first confirm safely, then run once; failed termination consumes the event and invalidates uncertain state. `Shift + Esc` is the exception: it invokes guarded confirmation, invalidates history and always passes to the app, even on failure, without a compensating edit. Ordinary modifier events pass through without confirming or cancelling.
- **Observed owned edits:** Unmodified Backspace still passes through to the host after normal core dispatch. A bounded receipt can preserve an unchanged owned word while trailing separators are removed one at a time, or retain a shortened word only when it exactly renders from one unique strict prefix of the original case-preserving keys in its visible language. This is not reverse transliteration. Exact before/after snapshots must prove the removed suffix, actual caret and document-length delta, unchanged outside context, token boundaries, absent mark and same session/revisions. Ambiguous prefixes, interior edits, merging neighbors, selected/modified/forward deletion and uncertain reads refuse retention. Only supported single-scalar suffix edits and separator CRLF deletion are recognized; arbitrary grapheme edits are not inferred. Earlier unaffected anchors may survive, later anchors are dropped rather than rebased, and the old adjacent flip is never revived. A shortened occurrence uses its visible language as the new learning baseline; cancel/failure does not learn and confirmed correction learns once for the retained keys. This does not automatically resume the old composition when typing another letter.
- **Unavailable historical extent:** Idle plain Esc may fall back to the existing ordinary adjacent conversion when document access is available but the reported zero length contradicts a valid nonzero collapsed caret with no foreign mark. Only historical provenance is retired. The adjacent path still requires its exact committed word-plus-delimiter and caret; this does not invent a document length or permit historical editing. Open/pending failures, other snapshot anomalies and held-Shift handling retain their guards.
- **Explicit local correction (`Shift + Space`):** Separate from the marked-composition path above, clients reporting zero document length with a valid nonzero caret can use `local_read` → `local_prepare` → exact word-only ranged IMK `insertText` → `local_ack`. The core renders retained original keys and verifies the actual left context (optional at document start), a nonempty right delimiter, exact word, selection and absent mark. A local window end is never treated as document end. This is direct committed replacement, not a reopened mark, so it has no separate Enter confirmation or Escape cancellation. Repeated cycling is supported; only the first acknowledged non-baseline correction per occurrence is learned. Terminal words without a delimiter or adequate witnesses are refused.
- **Bounded AX read source:** At the first owned word, the reader captures the original focused AX element and process. Binding requires the same native session, the same frontmost full bundle identifier/PID and the same AX element queried through that verified application's AX root, with two exact native/AX agreements on range, word/context text and selection/caret before the host handles Backspace or Left. Any required strict native U+FEFF retirement below precedes agreement; AX never rebases coordinates. After binding, selection, text and any optional suffix witness come from that chosen source; missing context is not EOF. Focus/process/security/mark/read mismatches invalidate authority, without falling back to stale IMK reads or reacquiring another field. Reads are bounded to the owned range and context, never full `AXValue` or document reads. Writes remain exact word-only IMK `insertText`: no AX writes, marked-text resume, simulated Backspaces or clipboard.
- **AX permission and limits:** `AXIsProcessTrusted` is checked without automatic prompting. Terminal/diagnostic permission does not establish permission for the Tacit input-method process. Where needed, the user explicitly grants Accessibility to installed Tacit (`~/Library/Input Methods/tacit.app`) in **System Settings > Privacy & Security > Device Control and Data Access** (called **Accessibility** on some macOS versions); permission must be checked for that process. Replacing a locally signed build may require macOS approval again. Missing permission or an unavailable original source leaves the existing native path in place, not an unsafe fallback after AX binding. Production must not toggle host `AXManualAccessibility`/`AXEnhancedUserInterface` attributes. Independent AX reads and headless tests do not establish physical host compatibility; input-method permission and host behavior require separate verification. Synchronous AX reads share an 80ms deadline per key event, including reentrant calls. Each message is capped at 20ms and no new read starts with less than 1ms remaining. Each asynchronous readback callback gets a fresh deadline. This does not guarantee OS call return times.
- **Asynchronous readback:** Unsettled commit reads retain an unacknowledged ticket bound to owner, generation and input/history revisions, with bounded reads around 50ms and 200ms. `capture_committed` must prove the actual word plus host delimiter without inventing the old caret. Exactly one observed nonrepeating plain Left after ASCII space permits the real word-end caret via explicit `moved_left` evidence. One requested Shift + Space may wait for that proof. Other edits, focus or security changes cancel pending authority while ordinary input continues normally. Repeated commands during an issued replacement are coalesced without extra edits; positively observed wrong text, witnesses or selection cannot regain authority from a later normal echo. Timers never retry indefinitely or perform compensating edits.
- **Deletion-derived owned segment:** A separate `delimiter_read` / `delimiter_prepare` / `delimiter_ack` transaction observes one plain Backspace at the immediately owned word's single ASCII-space end. The original host event is forwarded once. Two exact preflight reads and bounded post-delete prefix/word/caret/no-mark receipts can retain the original input range as an explicitly typed owned segment. Optional actually observed right text remains a witness; unavailable text is not EOF. This authority does not establish a new whole-word boundary and never makes arbitrary empty-boundary history eligible. Subsequent local replacement is restricted to that original segment and relies on the public ranged-insertion contract for unobserved outside text. Another deletion, unrelated edit, field/security change or failed receipt invalidates it. Known-length deletion verification remains separate. No ranged-mark recreation, synthetic Backspace or clipboard operation is used.
- **Leading-marker retirement:** Only an acknowledged Word-stage receipt for the pending, unflipped first word may retire an exact leading U+FEFF witness at offset zero. `capture_marker_read` checks eligibility without mutation; two exact word-plus-ASCII-space observations at offset zero and the matching end caret can authorize `capture_retire_marker`. Core validation atomically moves only that occurrence and its matching adjacent-commit anchor from 1 to 0, clears the retired witness, and settles the boundary receipt without learning or native editing. Interior format characters, unrelated anchors, unknown origins and arbitrary matching text never authorize relocation. This proves neither a document end nor a later deletion; unchanged pre-Backspace text/caret remains an old echo and must not grant segment authority.
- **Explicit command ownership:** The read-only `cycle_status` query reflects enabled/nonpaused input independently of historical availability. On macOS, Shift+Space advances the candidate during Japanese conversion. Otherwise, recognized Shift+Space is consumed even when no target can safely be corrected; disabled/paused input still passes through. This avoids turning failed correction into an accidental space, without imposing a Shift-hold threshold.
- **Transient privacy and invalidation:** History has fixed entry, input, word and payload limits; provenance stays in memory and is never persisted or logged. Same-field navigation and later owned typing can preserve it. Observed edits, uncertain coordinate continuity, field/session changes, reset, pause/policy changes, secure input or validation failure conservatively discard it rather than searching for matching text or guessing new anchors. Secure input discards transient state without learning and before client reads or mutations.

---

## 3. Language Decision Pipeline (`decide/`)

Whenever a word buffer is evaluated, it traverses a prioritized multi-stage evaluation pipeline:

### Stage 1: User Correction Lexicon (`LearningEngine`)
- Checks `lexicon.json`. If the user has manually corrected this word twice or more, statistical scoring is skipped, and the explicit override is applied immediately.

### Stage 2: English and Korean Typed Together (`SplittingEngine`, `CodeSwitch`)
- Handles tokens such as `githubdp` → `github` + `에`, `reportwha` → `report` + `좀`, `kakaotalkaptlswj` → `kakaotalk` + `메신저`, `nwp` → `n` + `제`.
- Every way to read the token as a path of **words** is scored on one scale (log probability) and the best path wins (`decide/codeswitch.rs`, a Viterbi search over a word lattice). There is no rule per case, and a token of any length is searched whole, so a story typed with no space at all is cut the same way as `githubdp`.
  - Edges: a listed English word (log frequency), an English run that is none (letter trigrams, less a fixed price), a listed Korean word, a particle or ending, a single Korean syllable that is in no word (its probability, or its jamo's for one never seen). A Korean edge has to compose to whole syllables (`ㅏ마맷미` is out), and a syllable no text has shown shares only the small mass that the once-seen syllables point to (Good-Turing), so a rare one costs far more than a common one. One letter or 2-4 capitals (`n`, `A`, `QR`) are a label only at the very start. A one-letter English word (`a`, `I`) never sits between Korean syllables.
  - Joins: each switch between English and Korean costs, more when it lands on an edge with no word behind it; a label may only be followed by the noun it names (a little more when more of the token follows: `B급의`) or by a case particle, and a case particle counts as Korean only when it has a word to attach to (English, a Korean word, a run of syllables: not a lone syllable that is no word). A path that begins in English and turns Korean pays a fixed price when the word before was Korean (`lead_en`), but not against a reading that is English all through.
  - The token is `Mixed` when the best path that switches beats the best single-language one by `margin`, and by a larger one when its Korean has no word, case particle, label noun or frequent one-syllable word to stand on (the 맥 of aortosclerosis); otherwise it goes on to stage 3.
- The weights are fitted, not chosen by hand: `lab --tune` (coordinate descent) and a search over whole sentences. See `lab/src/tune.rs`.
- To stay fast on every keystroke, tokens that are a whole English word, clean Korean, or (while typing) the start of a listed English word are skipped, and the lattice of the token typed last is kept: a new key only searches the last 48 keys again (about 0.6 ms at 1600 keys; the whole token took 78 ms). What each start key needs is walked along, one letter at a time, instead of asked afresh: the English word list and letter model (`Walk`), and the Hangul composition with the narrowing of the Korean word lists (`KoWalk`). Scores are kept for the last positions only (where each path came from is kept for all), and a token that comes in at once is searched in pieces, so memory stays flat however long the token is. A stretch of letters that is no word is first ruled out by the pack's word filter (`korean_word_filter.bin`, a 64 KB Bloom filter of every Korean word: it never misses a word and only sometimes lets a non-word through), so the Korean word lists are not searched for it.
- `MixedWord` (English stem + particle) remains as the plain shape the learning and the Esc readings use.

### Stage 3: Statistical Heuristic Engine (`HeuristicEngine`)
Standard non-mixed tokens are evaluated using statistical language models:
- **Character Trigrams**: Computes log-likelihood probabilities across sliding 3-character windows for each candidate language.
- **Vocabulary Lookups**:
  - English frequency vocabulary.
  - Korean morphological dictionary (evaluating whether the 2-set transliteration exists in Hangul word lists).
- **Contextual Smoothing (`DecisionContext`)**:
  - Incorporates the previous word's language and confidence score to prevent abrupt, erratic flickers within a continuous phrase.
- **Threshold Matching (`conversionThreshold`)**:
  - The default threshold is `0.5`. Terminal profiles can raise this to `0.97` to prevent short shell commands from being parsed as Korean.

---

## 4. Language Automata & Conversion (`lang/`)

### 4.1 Korean (2-Set Hangul Automata, `lang/hangul.rs`)
- Implements the complete Korean 2-set syllable automata, combining initial consonants (Choseong), medial vowels (Jungseong), and final consonants (Jongseong) into precomposed Unicode codepoints (`U+AC00` through `U+D7A3`).
- Handles complex consonants (`ㄳ`, `ㄵ`, `ㄶ`, `ㄺ`) and compound vowels (`ㅘ`, `ㅙ`, `ㅚ`, `ㅝ`) with accurate decomposition on backspace.

### 4.2 Japanese (Romaji & Kanji Engine, `lang/romaji.rs`, `decide/kanji.rs`)
- **Romaji-to-Kana**: Maps QWERTY input to Hiragana/Katakana based on modified Hepburn and Kunrei-shiki romanization, supporting double consonants (`tt` → `っ`) and nasal sounds (`nn` → `ん`).
- **IPADIC Kanji Conversion**: When Japanese is active, pressing `Space` triggers a Viterbi search against the IPADIC dictionary (390k lexical entries and connection cost matrices) to generate ranked Kanji candidates.
- **Frequency Calibration**: Integrates `wordfreq` Zipf frequency data so that modern, commonly used orthographies appear first.

---

## 5. Memory-Mapped Language Packs (`lang/pack.rs`)

Because Tacit runs as an in-process DLL loaded into every active application, memory efficiency and instant startup times are paramount.

- **Zero-Copy Binary Tables**: Trigram frequencies and lexical indices are precompiled into contiguous binary tables by `crates/packgen`.
- **Memory Mapping (`mmap`)**: Packs are mapped directly into virtual memory. Multiple processes concurrently running Tacit share the same underlying physical memory pages.
- **Modular Packaging**: Large dictionaries (such as the ~10MB Japanese IPADIC pack) are decoupled from the base binaries and only loaded if the user enables the language.

---

## 6. Storage & State Persistence (`store/`)

Per-user runtime configuration is located under `%APPDATA%\tacit\` (Windows) or `~/.config/tacit/` (Linux):
- `settings.json`: Global operational parameters (language cycle order, autocomplete toggles, enter key rules).
- `apps.json`: Per-executable rules (conversion thresholds, pass-through flags).
- `lexicon.json`: User-corrected word associations.
- `user_history.json`: Vocabulary frequency records for Tab autocomplete.
