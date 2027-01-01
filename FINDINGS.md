# tidelog — EigenScript findings

Language behaviors surfaced by writing a serialization format and persistent
store in EigenScript. Each is classified:

- **BUG** — a defect; fix upstream in EigenScript.
- **GAP** — a missing primitive the workload genuinely needs.
- **CONSTRAINT** — a real language limit with a clean in-language workaround;
  documented so the next consumer doesn't rediscover it.
- **BY-DESIGN** — behaves as intended; recorded to prevent a false alarm.

---

## F-CBOR-1 — preserve signed int64 and float64 through recovery — FIXED (#59)

EigenScript 0.49 introduced exact signed 64-bit integers. The old codec sent
whole numbers above 2^53 − 1 through float64, turning `9007199254740993` into
`9007199254740992.0`. It also wrote `5.0` as the integer byte `05`.

`num_type` distinguishes ints from floats even when they compare equal.
Integers use major type 0 or 1 with 64-bit shifts and masks. For negative
values, computing `-1 - v` avoids negating the minimum integer. Finite floats,
including `5.0` and `-0.0`, use float64. On v0.49.1, `f64_to_bytes` rejects
NaN and infinities. CBOR integers outside the signed 64-bit range remain
outside tidelog's value model.

On recovery, `buf_get` returns float bytes. Convert the header byte and each
argument byte to an int before doing arithmetic. Converting only the final
result would be too late to recover low bits lost during accumulation.

Existing records decode according to their CBOR types. A log alone cannot
recover digits already rounded away or distinguish a whole float previously
written as an integer from an original integer.

---

## F-CBOR-2 — bytes→value primitives missing — GAP → FIXED upstream (PR #248)

Two CBOR types needed primitives no builtin provided. Both became upstream
EigenScript builtins (PR #248, suite 2040/2040, ASan-clean):

1. **Text-string decode (`str_from_bytes`).** `ord of s[i]` returns a raw byte
   (lossless *encode*), but `chr` could not invert it for bytes ≥128 — `chr`
   treats its argument as a Unicode *codepoint* and emits UTF-8, not the byte.
   So a non-ASCII text string encoded faithfully but could not be decoded back
   into a native string. `str_from_bytes of <list|buffer>` writes bytes verbatim.
   (Strings are C-terminated, so a NUL byte ends the string — NUL-bearing binary
   stays in a buffer, which is exactly CBOR's byte-string/text-string split.)

2. **Float64 codec (`f64_to_bytes` / `f64_from_bytes`).** CBOR major-type 7
   needs the 8 raw IEEE-754 bytes of a double; 32-bit bitwise cannot reach them
   and there was no float→bytes path. The builtins emit/read big-endian IEEE-754
   (portable across host endianness). Verified against RFC 8949 Appendix A
   (`1.1` → `3ff199999999999a`, `-4.1` → `c010666666666666`).

This is the liferaft pattern repeating: the consumer project surfaces a real
missing primitive, which is added to the language rather than worked around.

---

## F-CBOR-3 — native boolean type was omitted by the codec — FIXED

On EigenScript v0.48.0, `type of (1 == 1)` is `"bool"`. The codec's
missing bool branch silently omitted values and could produce malformed CBOR.
Booleans now encode as CBOR simple `true`/`false` (`0xf5`/`0xf4`) and decode to
native booleans. Unsupported types throw rather than emitting partial output.

---

## F-STORE-1 — no binary-append file write — GAP → FIXED upstream (PR #249)

The store appends binary CBOR records to a log, but the only file-write builtin
was `write_text`: truncate-mode (`"w"`) and string-based (`strlen`), so it could
neither append nor write a record containing a NUL byte. `write_bytes of [path,
<list|buffer> {, append}]` (PR #249) writes raw bytes verbatim with an append
flag, pairing with the existing `read_bytes_buf` for recovery. Suite 2050/2050,
ASan-clean. The liferaft→#245 pattern a third time: a real missing primitive,
added to the language.

---

## Store-layer determinism — BY-DESIGN (verified)

The log bytes are a pure function of the operation sequence: CBOR's deterministic
profile fixes each record's encoding, the 4-byte length frame is arithmetic, and
the only I/O on the path (`read_bytes_buf`, `write_bytes`) touches no
nondeterministic builtin. Verified: the same op sequence produces a
byte-identical log across two fresh processes. This is the on-disk analog of
liferaft's in-memory replay determinism, and the foundation for the Phase 3
crash-recovery replay oracle.

The crash model is the simplest sound one: a crash = the process stops, leaving
the file with some byte prefix. Because the log is append-only, the only damage
is a torn *trailing* record; recovery keeps the maximal prefix of complete
length-framed records and discards the torn tail. Verified by a crash-injection
sweep that truncates at EVERY byte offset across several seeded op sequences
(874 checks) and asserts recovery equals an independent in-memory replay of the
surviving record prefix — exact at every possible crash point.

Replay oracle (EIGS_TRACE / EIGS_REPLAY, #50). The v0.49.2 tape carries
module sources, arguments, existence checks, file reads and write results.
The arguments include the store path. A live rerun with the same seed produces
the same digest, so the test deletes the recorded store and checks that strict
replay leaves it absent. Even a zero-operation live run creates an empty file.
The self-test also inserts an extra write result and requires strict replay
to reject it as unread.

---

## F-TEMPORAL-1 — native temporal interrogatives don't cover version history — CONSTRAINT

EigenScript's temporal interrogatives (`prev of x`, `what is x at <line>`) record
a *variable's assignment timeline*, keyed by the latest assignment / source line.
That is a different axis from a persistent store's *version history* (records on
disk), and the two don't compose into "value of key K as of version V." So
tidelog implements time travel itself: `store_open_at(path, v)` / `store_get_at`
replay a prefix of the append-only log. The log already carries the full history
for free, and these reads are pure functions of (path, version).

Not a defect — it marks the boundary of the observer/temporal system as a
language-level observation tool rather than a general history API. Recorded so a
future consumer doesn't expect `state_at`-style builtins to span durable
application state.

---

## F-STORE-2 — no atomic file replace / delete — GAP → FIXED upstream (PR #250)

Crash-safe compaction needs an *atomic* swap: write the compacted log to a temp
file, then replace the live log in one indivisible step so a crash can never
leave a half-written log. EigenScript's file I/O was create/read/append-only —
no rename, no delete. Added `rename of [old, new]` (atomic via `rename(2)`) and
`remove_file of path` (PR #250). Suite 2062/2062, ASan-clean. The fourth
primitive this port has driven into the language (after #248 ×2, #249).

---

## F-PORT-1 — the I/O contract is complete: byte-unmodified on bare metal — VERIFIED

The strongest test of this findings ledger: EigenOS M10 mounted `src/store.eigs`
+ `src/cbor.eigs` **byte-unmodified** on a bare-metal substrate (a raw ATA block
device under a script-implemented region layer providing this store's exact I/O
seam — `read_bytes_buf`, append-mode `write_bytes`, atomic `rename`,
`file_exists`). Zero new findings: the four primitives this port drove upstream
(#248 ×2, #249, #250) were *exactly sufficient* — nothing else was missing,
nothing was worked around.

Re-proven with no OS underneath: recovery-equivalence reopen, the every-offset
crash-truncation sweep (recovery exact at all byte offsets against the
committed-record-prefix oracle), compaction (byte-deterministic, through a
rename whose atomicity the region layer *earns* via double-buffered superblocks
— `rename(2)` was a POSIX loan; bare metal repaid it), and temporal reads
reaching behind a machine reboot (`store_get_at` returned a pre-overwrite value
after power-cycling the guest). One deployment constraint surfaced: store paths
≤ 12 chars, so the `".compact"` temp name fits the region layer's 20-byte names.
