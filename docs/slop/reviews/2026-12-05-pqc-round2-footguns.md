# Footgun review, round 2 — `c722a52..bd93e63`

Read `2026-12-05-pqc-triage.md` first; nothing it says is fixed is re-reported
here except where the fix is incomplete. All checks below were run against
`bd93e63` with a clean tree (restored after each temporary swap; `git status`
clean at the end).

## Required

### 1. The C header constant will rot silently — nothing ties it to `frame.max_wire_record_len`

`include/baskingspot_tls.h:124` defines `BASKINGSPOT_TLS_MAX_RECORD_LEN 16645`.
That is correct **today**: `src/frame.zig` gives `max_wire_record_len =
header_len(5) + max_ciphertext_len(16640) = 16645`. But the number is
hand-written in C with no cross-check anywhere:

- `src/capi.zig` sizes its own buffers from `frame.max_wire_record_len`
  (lines 484–610) and never reads the header constant.
- No test `@cImport`s the header to assert the two agree (the C ABI build
  already links and copies the header to `zig-out/include/`, so the import is
  available).
- `zig-out/include/baskingspot_tls.h` is a generated copy and ignored, so a
  mismatch would not even show up as a diff there.

If `max_ciphertext_len` or `header_len` ever changes (e.g. a future suite with
larger expansion, or a deliberate max-fragment change), the C constant silently
disagrees with the engine: C consumers sizing to the header get
`BUFFER_TOO_SHORT` on records the engine considers legal, or worse. Fix: a
comptime test in `capi.zig` (or a build check) asserting the `@cImport`ed
constant equals `frame.max_wire_record_len`, plus a pointer comment in both
files naming each other.

Secondary, same hunk: the comment says "header, up to 2^14 plaintext, and the
AEAD expansion." The 256 is not the AEAD expansion — the shipped AEADs expand
by 16 — it is the RFC 8446 §5.2 maximum record expansion allowance (which also
covers padding). The comment should name §5.2, or a reader will "correct" 16645
to 16405 and break it.

### 2. `replay_fixture.section()` still has the unchecked-copy class that footgun 1 fixed for `records.len`

Footgun 1 added `if (records.len > buffer len) return error.BufferTooShort` to
`replayHandshake`. But `src/bench/replay_fixture.zig:section()` does
`@memcpy(out[0..bytes.len], bytes)` with no length guard. Both callers pass
`[2048]u8`; the committed sections decode to ~755 bytes, so it is fine today.
The failure mode: a future capture with a larger first flight (a hybrid
ClientHello capture, a flight split differently, a peer sending a bigger
certificate) grows a section past 2048 and the slice `out[0..bytes.len]`
panics in Debug — and is UB in the ReleaseFast bench, which is exactly the
class the gate was built to prevent. The gate test would catch it in Debug
first, but the bench path can reach it independently. Fix: return
`error.BufferTooShort` (or size the buffer at comptime from the decoded
length, which is available since the fixture decodes at comptime).

## Recommended

### 3. The gate test's provenance comment is wrong and will send the next regenerator to the wrong backend

`src/test/openssl_replay_gate.zig` says "The committed archive was recorded
against the native backend's ClientHello." That is false:

- The documented regeneration command (`src/bench/replay_inputs.zig:11`) is
  `zig build generate-replay-fixtures -Dcrypto=openssl`.
- `capture_verify_schemes` in `replay_fixture.zig` is byte-identical to
  `provider_verify_schemes` (`src/capabilities.zig:115`) — the libcrypto list.
  Native's list (`native_verify_schemes`, line 125) has six entries including
  `rsa_pss_rsae_sha512`, so `captureMatchesBackend()` is **false on native**.

Consequence if someone trusts the comment and regenerates on native: the
native build skips the gate (looks green), the committed fixture now encodes a
six-scheme hello, and the next openssl `just test` fails with
`AuthenticationFailed` — loud, but the message says nothing about backend
provenance, and the author is now debugging the engine instead of the fixture.
Fix the comment to say "recorded against a libcrypto (openssl) backend"; the
generator cannot import `capabilities`, so the txtar carries no metadata —
consider naming the recording backend in the fixture filename or a `--`
metadata comment section so a wrong-backend regeneration is diagnosable.

Related, verified fine: gate *placement* is correct. `src/test.zig` is only
wired into the libcrypto test module; `build.zig` returns early to
`src/test_native.zig` for `-Dcrypto=native` (line 168), and `just test` pins
`-Dcrypto=openssl` (`just/check.just`). A future regeneration on aws-lc or
BoringSSL produces a byte-identical hello (all libcrypto rows share
`provider_verify_schemes`) and the gate accepts it; approved-only builds skip
cleanly. The only quiet case is native, and there the gate skips visibly as a
skip count, not a pass.

### 4. CHANGELOG makes a performance-flavored claim for #247 with no capture

`CHANGELOG.md:17–19`: "Offering SecP384r1MLKEM1024 no longer costs a P-384
fixed-base multiplication on connections that select another group (#247)."
This change ships no perf capture, and the repo rule is that a benchmark row
or capture backs any performance claim a user would notice. The claim is
defensible as an algebraic fact (the computation provably no longer runs —
`src/handshake_key_pairs.zig:249` defers it), but the changelog wording reads
as a measured speedup. Either reword as behavior — "the P-384 public key is
computed only when a connection selects a group that uses it" — or attach the
numbers from the issue as a capture under `docs/research/perf/`. The source
comments in `handshake_key_pairs.zig` (lines 88, 249) make the same claim;
those are fine as code comments but cite no measurement either.

### 5. `docs/slop/reviews/` is unindexed in the slop README

The five new review files are correctly placed (agent notes under `docs/slop/`,
no human document links in — `just lint` passes, verified). But
`docs/slop/README.md`'s Contents list names every other directory
(`security/`) and file; `reviews/` is absent. One line keeps a cold session
from re-inventing the directory. Do not wire it into the research index.

## Verified non-findings (evidence, so nobody re-litigates)

**The replay pipeline works end to end.** I ran the documented regeneration:

    nix develop -c bash -c 'zig build generate-replay-fixtures -Dcrypto=openssl > /tmp/replay_regen.txt'

- Output starts with the leading blank line the comment tells you to strip;
  stripping `tail -n +2` reproduces the committed fixture's exact section
  names and order.
- Per-section record structure matches the committed fixture: 6 records each,
  same content types (`0x16, 0x14, 0x17, 0x17, 0x17, 0x17`), same lengths
  within ±1 byte (server randomness); decoding consumes every byte (tail 0).
- With the regenerated file swapped in (restored afterwards), the full
  `zig build test -Dcrypto=openssl` passes: 1108 passed, 0 failed, 9 skipped.

**A stale fixture is caught loudly.** Mutation check: flipping one byte of
`client_random` in `replay_inputs.zig` (restored afterwards) makes the gate
fail with a named cause — `replay fixture aes128.records.b64 failed:
AuthenticationFailed`, 1107 passed / 1 failed / TESTS FAILED. The gate rebuilds
the ClientHello from `replay_inputs.zig` at test time, so any divergence
between inputs and fixture breaks the Finished MAC. That is the right failure.

**Buffer arithmetic in the new tests.** `client_hello.zig` test: 1447-byte
hello in a 4096 buffer (and the length is asserted, so growth is caught);
`handshake_core_phases.zig` `sh_buf: [2048]` against a 1120-byte hybrid share
(~1130 wire) — fine today, gets within ~460 bytes if a ML-KEM-1024 share ever
becomes default, at which point the test fails loudly rather than silently;
interop helpers use `RecordBuffer.Storage` (= `min_storage` = full
`max_wire_record_len`, any single record fits) and 4096 out buffers against a
1452-byte hybrid first flight. No hard-coded size is at its limit except
`section()` above.

**Commands run:** regeneration (passed), full openssl test suite against the
regenerated fixture (passed), mutation of `replay_inputs.zig` (gate failed as
intended), `just lint` (passed). Tree restored clean after every swap.

## Top risks

1. **`BASKINGSPOT_TLS_MAX_RECORD_LEN` rot** — silent, invisible to every gate,
   and it is the number C consumers size buffers by. One comptime assert
   closes it.
2. **`section()`'s unchecked `@memcpy`** — ReleaseFast UB in the bench the
   moment a capture section grows past 2048; the exact class the round-1 fix
   was about, one function over.
3. **The gate's wrong "recorded against native" comment** — a regenerator who
   believes it produces a fixture that skips green on native and fails
   confusingly (`AuthenticationFailed`, no backend hint) on every libcrypto
   gate.
