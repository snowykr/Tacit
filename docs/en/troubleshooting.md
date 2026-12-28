# Tacit Troubleshooting & Application Compatibility

This guide resolves common configuration issues, key conflicts, and application quirks when using Tacit.

[한국어](../ko/troubleshooting.md) · [English Docs Index](README.md)

---

When reporting a problem, use **진단 정보 복사** (Copy diagnostic information) at the top of the dashboard. The report excludes typed text, learned words, user paths and authentication tokens. The foreground app and its rules refer to the window active when the button is used; unavailable OS information is `null`. If clipboard access is blocked, copy the selectable report manually.

## 1. KakaoTalk & Legacy IMM32 App Compatibility

### 1.1 Characters Splitting Syllable-by-Syllable (`ㅌpㅅmㅌm`)
Legacy Windows applications—including KakaoTalk, older versions of Office, Notepad, and RichEdit controls—use the legacy **IMM32** subsystem rather than modern TSF.

#### Technical Background:
- Windows translates TSF composition events into IMM32 `WM_IME_COMPOSITION` messages.
- For Korean IMEs, Windows enforces a hardcoded constraint: **"Korean composition must never exceed 1 syllable (Interim state)."**
- Because Tacit presents an entire composing word with dotted previews, registering as a Korean IME causes Windows to prematurely finalize each keystroke. Typing `테스트` degenerates into `ㅌpㅅmㅌm`.

#### The Solution:
- Tacit registers under the **English (United States)** keyboard layout.
- In English layouts, Windows does not enforce single-character interim constraints, preserving multi-syllable word previews across all IMM32 applications.
- Seeing `ENG` in the Windows notification tray is intentional and expected.

### 1.2 Using the Native Microsoft Korean IME in Specific Apps
If corporate security software or banking applications require the official Microsoft Korean IME, configure an override in `apps.json`:

```json
{
  "banking_client.exe": {
    "useSystemIme": true
  }
}
```
Windows will automatically switch to the Microsoft Korean IME whenever that window gains focus, restoring Tacit when switching away.

---

## 2. Terminal & Console Optimization

### 2.1 Short Commands Becoming Hangul (`ls` → `ㅣㄴ`)
In shell environments, brief commands such as `ls`, `cd`, `dir`, `git`, or `cat` can occasionally be misclassified as Korean.

#### Solution:
Terminals such as Windows Terminal, cmd, PowerShell, WezTerm and Alacritty already ship with this rule built in, so you don't need to write anything. The snippet below is for a terminal that isn't on that list — raise the classification threshold (`conversionThreshold`) in `apps.json` from the default `0.5` to `0.97`:

```json
{
  "windowsterminal.exe": {
    "conversionThreshold": 0.97
  },
  "powershell.exe": {
    "conversionThreshold": 0.97
  },
  "cmd.exe": {
    "conversionThreshold": 0.97
  }
}
```
At `0.97`, Tacit requires overwhelming statistical evidence before converting keystrokes to Korean.

---

## 3. Editor (Vim, VSCode) and Gaming Configuration

### 3.1 Vim/VSCode: Esc Key Not Returning to Normal Mode
By default, pressing `Esc` triggers Tacit's language cycling. In modal editors like Vim, this intercepts your attempt to return to Normal Mode.

#### Solution:
Enable `"escapeToApp": true` for your editor processes:

```json
{
  "code.exe": {
    "escapeToApp": true
  },
  "gvim.exe": {
    "escapeToApp": true
  }
}
```
- Plain `Esc` keypresses are forwarded to the editor under this policy, except that `Esc` still cancels an already-open macOS historical reconversion.
- Language cycling remains accessible via **`Shift + Space` on macOS** and **`Ctrl + Shift + Space` on Windows**. The existing Windows/Linux `Shift + Esc` and macOS held-left/right-Shift gesture remain available (see the gesture FAQ below). On macOS, `Shift + Esc` invokes guarded confirmation of ordinary or historical composition, invalidates history and always passes to the app instead of cycling or cancelling, even if confirmation fails; no compensating edit is attempted.

### 3.2 Full Pass-Through for Games
To eliminate any input interference in games, disable Tacit per executable:

```json
{
  "overwatch.exe": {
    "enabled": false
  },
  "steam.exe": {
    "enabled": false
  }
}
```

---

## 4. Diagnostics & Debug Logging (`debug.on`)

When troubleshooting crashes or unexpected behavior in a specific program:

### 4.1 Enabling Event Logs
1. Navigate to `%APPDATA%\tacit\` (Windows) or your OS configuration folder.
2. Create an empty file named **`debug.on`**.
3. Relaunch the target application and reproduce the issue.
4. Open the newly generated **`debug.log`** file to inspect real-time TSF lifecycle events (focus acquisition, composition lifecycle, caret tracking).

> 🔒 **Privacy Guarantee**: Debug logs never capture typed text or keystrokes. Only internal TSF event IDs and error codes are recorded. Remember to delete `debug.on` after diagnostics.

### 4.2 RichEdit Diagnostic Harness
Test how RichEdit controls respond to TSF and IMM messages using the built-in laboratory:

```powershell
# Simulate tacit interactions
cargo run -p tacit-tip --example richedit_lab -- --ts

# Compare against standard Microsoft IME interactions
cargo run -p tacit-tip --example richedit_lab -- --ms
```

---

## 5. Frequently Asked Questions (FAQ)

### Q: Why does the Windows taskbar show 'ENG' instead of '한'?
**A:** This is by design. Registering under the English (US) layout prevents Windows from clipping multi-syllable Korean words in legacy IMM32 software like KakaoTalk.

### Q: Pressing Esc right after typing a word doesn't flip it.
**A:** Post-commit undo/flip requires that the host application permits the input method to inspect preceding text. Terminals or sandboxed input boxes that deny caret-reading permissions pass `Esc` straight to the app. This adjacent-word behavior is distinct from macOS recent-word reconversion below. On macOS, if only total document extent is unavailable, plain `Esc` and the held-left/right-Shift gesture can still flip the just-committed word when its exact adjacent text, delimiter and caret can be verified. This does not reopen a historical mark and does not apply after Backspace or other edits end the adjacent correction window.

### Q: How do I cycle languages on macOS without intercepting Esc?
**A:** Press **Shift + Space**, without other modifiers, to cycle directly. The additional two-Shift gesture also remains available: hold **left Shift for at least 300 ms**, then press **right Shift** to cycle immediately while left Shift remains held. Release right Shift before each further press; there is no limit on the total left hold. Holding left alone produces no HUD, document read or edit. An early right tap does not cycle, but a fresh right press after 300 ms can work in the same left hold. Holding an early right press past the threshold does not trigger anything by itself. Releasing left Shift ends readiness, leaving the owned mark open: release it before plain `Enter` to confirm or plain `Esc` to cancel.

After activation or interruption, Tacit must first observe all modifiers released; ordinary unmodified typing naturally supplies this baseline. Right-first presses, another key/modifier, focus/session changes or secure input interrupt readiness until a new all-up observation. Every original modifier event still reaches the app. Recognition uses ordered IMK key codes and device-independent aggregate flags, not device-dependent sided bits or global key polling. Indistinguishable forged or lost event streams cannot authenticate physical key state.

Some Chromium-based hosts deliver duplicated modifier transitions that cancel the two-Shift gesture. Use **Shift + Space** on macOS instead: its ordinary key-down invokes the same cycle command without depending on left/right modifier transitions or a 300 ms hold. Control, Option or Command combinations do not invoke this command. Windows uses **Ctrl + Shift + Space**, retaining its existing Japanese alternate-width Shift + Space behavior and Shift + Esc command.

Keyboard remappers, Sticky Keys and other accessibility features may hide or alter the left/right modifier events Tacit needs. If these events are unavailable, the gesture cannot be recognized; holding left Shift alone or keeping right Shift pressed is not a substitute for a fresh right press. The gesture itself requires no new Accessibility permission, global hook, user setting or dependency; the optional AX read source below has a separate permission boundary. Windows and Linux continue to use `Shift + Esc`. On macOS, that shortcut instead invokes guarded confirmation of ordinary or historical composition, invalidates history and always passes to the app without cycling or cancelling. Even if historical confirmation fails validation, the shortcut still passes through; no compensating edit is attempted. Plain `Esc` policy is unchanged.

### Q: On macOS, how do I reconvert an earlier word under the caret?
**A:** Move the caret **inside or exactly at the end of** a recent, unchanged whole word typed through Tacit in the same input session, with no text selected or other composition open. Press `Shift + Space`, `Esc` where app policy permits, or use the standalone left Shift + right Shift gesture described above. The word changes to the next distinct English/Korean-family reading and only that word is marked. While it is marked:
- Further right Shift presses while left Shift is held cycle supported readings.
- Release left Shift, then `Enter` confirms without inserting a newline.
- Release left Shift, then plain `Esc` cancels and restores the exact word shown before opening.

Both confirmation and cancellation put the caret at the resulting word end, **before the existing space, punctuation or later text**. Other non-modifier keys first confirm safely, then run once. Ordinary modifier events pass through without settling the transaction. If confirmation cannot be validated, the event is consumed and uncertain history is discarded rather than applying another edit. `Shift + Esc` is exempt: it invokes guarded confirmation, invalidates history and always passes to the app, even on failure, without a compensating edit.

When the host cannot provide total document extent, `Shift + Space` can use **verified local committed replacement** instead. It does not reopen a marked composition and has no separate Enter confirmation or Escape cancellation. Cycle again at the resulting word end with `Shift + Space`. The original word and neighboring witnesses must be verified, so a terminal word with no trailing delimiter cannot use this path. Brief asynchronous readback handles commit settlement; there is no one-second key hold. One command can wait for capture proof, but other editing/focus changes cancel it, and repeats during an issued replacement are coalesced.

### Q: Can I cycle after committing with Space and deleting that space with Backspace?
**A:** For hosts without document extent, Tacit separately tracks one plain Backspace removing the single ASCII space after the immediately owned committed word. Exact preflight of the original word, left context, space and caret, followed by matching word/prefix and the moved caret, can retain authority to replace only that original input segment. This does not establish a new whole-word boundary or document end; outside text relies on the documented ranged-replacement contract. An actually observed right witness is also checked, while an unavailable read never proves EOF. Selected deletion, another Backspace into the word, unrelated editing/focus changes or unverifiable reads invalidate this authority. No mark is reopened, so there is no separate Enter confirmation or Escape cancellation.

This local path has an optional bounded AX read source. It captures the original focused field/process at the first owned word and binds only in the same native session, with the same frontmost full bundle identifier/PID and AX element. Before the host handles Backspace or Left, two native/AX observations must agree exactly on range, word/context text and selection/caret. Any required leading U+FEFF retirement must first pass the strict native checks described in [Architecture](architecture.md#recent-committed-word-reconversion-macos); AX does not rebase coordinates. After binding, selection, text and optional suffix context come from that source, and missing context is not EOF. Focus/process/security/mark/read mismatches invalidate the operation, without reverting to stale IMK or acquiring another field. No full `AXValue` or document reads are used. Replacement remains exact word-only IMK `insertText`, never AX writes, marked-text resume, simulated Backspaces or clipboard.

**Current Discord limitation:** The development candidate still fails the automated `word → Space → Backspace → Shift + Space` test, even with permission granted. In the same trusted Tacit process, the focused-element query fails with `cannotComplete` inside the IMK key callback but succeeds outside callbacks; idle field capture and selection reading also succeed. Permission re-registration, Discord restart and application-scoped AX routing did not fix reconversion. Moving reads outside callbacks is not yet an approved fix: original-field ownership and input-event ordering must remain verifiable.

Tacit checks `AXIsProcessTrusted` without automatically prompting. A terminal or diagnostic tool's Accessibility permission does **not** grant the input method permission. Where needed, explicitly grant installed Tacit (`~/Library/Input Methods/tacit.app`) access in **System Settings > Privacy & Security > Device Control and Data Access** (called **Accessibility** on some macOS versions). Check permission for the input-method process itself. Replacing a locally signed build may require macOS approval again. Missing permission or an unavailable original source leaves the existing native path unchanged; this is not a fallback after an AX-bound mismatch. Production does not toggle the host's `AXManualAccessibility`/`AXEnhancedUserInterface`. An independent AX read or passing headless test does not prove compatibility with a physical host. Verify the actual input-method permission and app behavior; unsupported or inconsistent observations remain refused.

In an enabled macOS input field, a recognized Shift + Space is always consumed as a correction command. No target or failed validation makes it a no-op, not an inserted space. Paused/per-app-disabled input passes it to the host. There is no minimum Shift hold, but the Space key-down must actually carry Shift.

### Q: Why won't an earlier macOS word reopen, or why did its history disappear?
**A:** Only a bounded set of recent Tacit-owned English, Korean and supported English+Korean whole-word occurrences is retained. Pasted/preexisting words, changed words, completions, split fragments and Japanese historical reconversion are excluded. The word end immediately before its delimiter or at document end is eligible; the word start, a position after the delimiter, a selection, or no distinct alternative prevents historical reopening. After-delimiter adjacent cycling is a separate path. The word insertion must already have been acknowledged. A pending delimiter can then be verified at its exact original range even after the caret moves within that witnessed range; the real selection is retained. Moving the caret cannot manufacture missing word ownership or acknowledge changed text. Plain Backspace can preserve an unchanged owned word across repeated trailing-separator removal after exact native before/after verification. Deleting its final character can retain only a uniquely proven prefix of the original keys in the visible language; ambiguous prefixes, arbitrary/interior changes and selections do not restore provenance. This enables reconversion of the verified remaining word, not automatic resumption of its old composition while typing. A client without a trustworthy document extent still cannot use historical reconversion; idle plain Esc can preserve the independently checked ordinary adjacent conversion on the specific zero-length/nonzero-caret refusal. Other platforms' historical behavior and ordinary Japanese input are unchanged.

The host must support documented public InputMethodKit document access, exact text reads and ranged marking/replacement with stable document-relative UTF-16 coordinates. Once Tacit issues a historical mark, its controller tracks ownership and the exact issued range, validating authoritative text, caret, read ranges, document length and surrounding text. The IMK proxy's `markedRange` echo can have an offset even when the host marks the correct word; that echo alone does not override validated ownership. Before reopening, an existing foreign mark still prevents the operation. Secure fields, unsupported clients, unknown read origins, incomplete reads or failed checks refuse this feature while preserving ordinary typing; there is no setting that bypasses these checks. Same-field navigation alone can preserve history, but observed edits, field/session changes, reset, pause/policy changes, secure input or uncertain coordinates conservatively invalidate it. Matching text later does not restore ownership.

The original-input provenance is bounded, memory-only, and never saved or logged. Changed confirmation learns only after native acknowledgement; cancellation or failure does not learn. An observable mismatch stops further historical edits and learning without retrying or attempting compensating edits. IMK does not provide universal revisions or atomic compare-and-apply. A host that marks the wrong range but returns otherwise identical text, caret, ranges and length cannot be distinguished through these observations alone. Such metadata-only violations, invisible same-text replacements and clients violating the documented contract are outside the guarantee; postflight checks cannot undo damage from such clients. This is not a universal host-safety guarantee, and passing in-process tests alone does not establish installed cross-process IMK support. See [Architecture](architecture.md#recent-committed-word-reconversion-macos) for the boundaries.

### Q: The Hangul key (language switch) or Alt+Hangul (pause) doesn't respond.
**A:** On certain laptop keyboards, the Hangul key sends Right Alt (`VK_RMENU`). To fix it, open the dashboard's **Keys** (키) tab, press **Set Han/Eng key**, and hit the key you actually use — or set `"hangulKey"` in `settings.json` directly (for example `"RAlt"`). On macOS, use **Option + Space**. On Linux, use the **Hangul** or **Pause** key.
