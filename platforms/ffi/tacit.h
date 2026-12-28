/* C interface of the tacit input method (libtacit_ffi). See src/lib.rs. */
#ifndef TACIT_H
#define TACIT_H
#include <stdint.h>

typedef struct TacitHandle TacitHandle;

/* dir: where settings.json, apps.json and lexicon.json live. NULL on failure. */
TacitHandle *ts_new(const char *dir);
void ts_free(TacitHandle *h);
void ts_string_free(char *s);

/* A new text field in the program `app` (NULL or "" when unknown). Call when changing fields. */
void ts_activate(TacitHandle *h, const char *app);

/* kind: 0 letter, 1 printable, 2 delete, 3 escape, 4 cycle, 5 enter, 6 tab, else other.
   before (for ts_key and ts_toggle_pause): the text before the caret, ending with the composing
   text. before_start is its first UTF-16 coordinate in the host's stable text-field/document
   coordinate domain, not an offset relative to this supplied substring. When before is NULL,
   before_start is the bridge-owned composition's start. Negative before_start (normally -1)
   means the supplied coordinate identity is unknown. NULL before preserves an already-known
   owned composing origin; an originally unknown origin stays unknown. A later matching suffix
   cannot establish the identity of an unknown-origin commit or restore its correction window.
   NULL before retains only the bridge's current composition; a non-NULL value, including "", is
   authoritative: a mismatch with an owned composition invalidates it; idle same-field navigation
   does not itself reset recent ownership. Keep one coordinate domain for calls on a text field;
   call ts_activate for a new field, ts_reset for an invalidated coordinate domain, and
   ts_end_composition for normal same-field composition termination. Temporary loss of context
   may use NULL/-1 for an owned composition; historical document-access loss must invalidate.
   Returns "1" (consumed) or "0", then each command preceded by U+0001:
   M<text> set the composing text, I<text> commit it (replacing the composing text),
   B<n> delete n UTF-16 units before the caret. Free with ts_string_free. */
char *ts_key(TacitHandle *h, int kind, uint32_t ch, const char *before, int64_t before_start);
void ts_reset(TacitHandle *h);
char *ts_toggle_pause(TacitHandle *h, const char *before, int64_t before_start);
int ts_paused(TacitHandle *h);
/* Whether a Japanese candidate conversion is open. */
int ts_is_converting(TacitHandle *h);

/* Same-field ordinary termination, using only owned composing text and its saved origin.
   Returns the ordinary consumed/M/I/B protocol; preserves eligible recent ownership.
   While a historical edit/mark is pending, returns consumed "1" without mutation, as do
   ordinary key/pause operations: terminate through prepare/ack first. NULL handle/panic
   returns "0", never success. Free the returned string with ts_string_free. */
char *ts_end_composition(TacitHandle *h);

/* Secure/anomalous teardown: clears ordinary/recent/pending/open ownership without client
   calls, finalization, learning, or History access. NULL is ignored. Not a reset alias. */
void ts_discard(TacitHandle *h);

/* Historical JSON protocol (strict UTF-8, closed tagged enums; unknown fields rejected).
   Request is borrowed only for this call, NUL-terminated, at most 65536 bytes excluding NUL.
   The caller must provide readable bytes through the first NUL, or 65537 readable bytes if
   oversized/unterminated. Invalid/null/oversized requests invalidate recent ownership and
   return error. NULL handles/panics return error, never success. No native call occurs while
   the Rust handle mutex is held: an edit reply is ONLY a proposal, not applied success.

   Range R = {"location":int64,"length":int64}; coordinates are nonnegative document-relative
   UTF-16 units, with checked addition. IDs are nonzero canonical decimal STRINGS, never JSON
   floating-point numbers. Mark absence is null, not a sentinel range.
   Snapshot S = {"document_length":int64,"start":int64,"text":string,
                 "selected":R,"marked":R|null}.
   S describes the actual bounded read origin/text, at most 4098 UTF-16 units. Its selected
   and marked ranges must be covered by the read. Do not report requested origins as actual.
   Observation O = {"range":R,"text":string,"selected":R,"marked":R|null}.
   O is exact actualRange readback of the requested local window (word, delimiter or
   bounded context); no document-length query is required.

   Requests (the listed fields are exact):
     {"type":"enable","enabled":bool}
     {"type":"cycle_status"}
     {"type":"capture"}
     {"type":"capture_ack","id":string,"stage":"word"|"boundary","observation":O|null}
     {"type":"capture_marker_read","id":string}
     {"type":"capture_retire_marker","id":string,"observation":O}
     {"type":"capture_committed","id":string,"moved_left":bool,"observation":O}
     {"type":"local_read","selected":R}
     {"type":"local_prepare","observation":O}
     {"type":"local_ack","id":string,"observation":O|null}
     {"type":"prepare","action":"open"|"cycle"|"confirm"|"cancel","snapshot":S}
     {"type":"ack","id":string,"snapshot":S|null}
     {"type":"delimiter_read","selected":R}
     {"type":"delimiter_prepare","observation":O,"right":O|null}
     {"type":"delimiter_ack","id":string,"observation":O|null}
     {"type":"delimiter_cancel"}
     {"type":"idle_commit"}
     {"type":"delete_prepare","snapshot":S}
     {"type":"delete_ack","id":string,"snapshot":S|null}
     {"type":"invalidate"}
   Enable only for conforming document-access clients with authoritative coordinates. Retained
   provenance is transient: at most 20 occurrences, 256 ASCII letter inputs per word, 1024
   UTF-16 units per word and 16 KiB retained string payload. IDs are never reused on reset.
   Idle open maps plain Esc and respects escape_to_app; on macOS, idle cycle maps each
   fresh right Shift down while left Shift remains held for >=300 ms and opens regardless of
   that policy. Right release is required before another cycle; left release only ends
   readiness, leaving any owned mark open for plain Enter/Esc after both Shifts are released.
   macOS Shift+Esc settles composition and passes through to the host, without cycling or
   cancelling reconversion. Windows/Linux retain Shift+Esc cycling.
   Active cycle cycles. Open advances to the next distinct EN/KO
   rendering of a recent owned word when the collapsed caret satisfies
   word_start < caret <= word_end (end included, start excluded). No escape flag.

   Replies (the listed fields are exact):
     {"status":"disabled"} | {"status":"none"} | {"status":"accepted"}
     {"status":"capture","id":string,"occurrence":string,"range":R,"text":string,
       "boundary":string,"stage":"word"|"boundary"}
     {"status":"edit","id":string,"action":"mark"|"insert","range":R,
       "text":string,"caret":int64}
     {"status":"local_target","range":R} | {"status":"delete_ready","id":string}
     {"status":"rejected","reason":string} | {"status":"error","reason":string}
   Capture id is a receipt, distinct from stable occurrence. The two-stage capture_ack path requires
   exact word acknowledgement after native insertion and no mark. A passed-through delimiter
   then requires word+boundary observation at the next event, never synthetic insertion.
   Alternatively, capture_committed verifies the settled word plus nonempty host delimiter
   without a prior word ack. Require no intervening edits and a collapsed caret after the
   delimiter. Set moved_left only for exactly one observed plain Left after ASCII Space;
   in that case the actual collapsed caret must be immediately before that Space.
   An immediate flip gets a fresh receipt on the SAME occurrence, directly at boundary stage.

   delete_ready authorizes observation of one host Backspace, not a synthetic edit or a
   completed deletion. Pass the original key through once. Use the returned id to send
   delimiter_ack with the local postflight observation after delimiter_prepare, or delete_ack
   with the postflight snapshot after delete_prepare. delimiter_prepare.right may be null
   when optional right context is unknown; this does not establish document end. Otherwise
   right extends the same observation by 1 or 2 UTF-16 units with unchanged selection.
   For delimiter_ack read from the same origin, omitting the deleted Space and including
   only the suffix witnessed by right (none for null). The caret moves back one unit.
   Replayed/stale IDs cannot settle a newer operation. Null observations/snapshots in ack
   requests report failed native access/application, not success. After rejected validation invalidate rather
   than attempting compensating edits or reconstructing ownership from text equality.

   For prepare, apply edit synchronously using EXACT document-relative ranged mark/insert,
   then ack its id with the actual postflight snapshot. Verify exact text, mark, caret,
   document-length delta and unchanged bounded outside context. Mark uses string-relative
   end selection (UTF-16 length,0). For local_prepare, use ranged insert and local_ack with
   the full post-edit window at the local_prepare origin: unchanged left context, new word,
   and retained right context. Use their combined UTF-16 length, not a document length.
   Require no mark and a collapsed caret at the new word end.
   Never translate historical edits to ordinary M/I/B or reinsert delimiters/suffixes. Confirm
   keeps the shown word, cancel restores the pre-open word; both remove the mark and end at
   the resulting word end before the retained delimiter. Secure/lifecycle changes
   invalidate ownership before further reads or mutations. No ABI negotiation or fallback.

   Reply is an independent owned NUL-terminated allocation, freed exactly once with
   ts_string_free. Allocation failure may return NULL; NULL is never successful application. */
char *ts_reconversion(TacitHandle *h, const char *request);

#endif
