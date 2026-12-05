# Footgun review — c722a52 "kex: default to X25519MLKEM768 on both roles"

Reviewed at HEAD = c722a52, clean tree (`git status` empty). Findings ranked by
how quietly they would fail: #1 can fail as silent UB, #2 fails only against a
live peer, #3 fails at a C consumer's runtime with no doc guidance, #4 is a lie
in a human doc, #5+#6 are watch-items, #7 is an unexplained observation.

---

## Required

### 1. The OpenSSL replay fixture is ungated, and a bad regeneration fails as UB — not as an error (quietest)

The two `.hybrid = .empty` pins (`src/bench/record_protection.zig:97-100`,
`src/bench/generate_replay_fixtures.zig:99-101`) are load-bearing in *both*
directions, and nothing in CI checks them:

- **No gate consumes the fixture.** `tests/fixtures/openssl_replay.txtar` is
  read only by `src/bench/record_protection.zig` (grep: no other consumer).
  That file is a *bench* module (`src/bench.zig`), not a test. `just ci` runs
  `bench-adapter-test`, which is `pytest bench/tests` (the Python EC2 adapter),
  and `check-backend-aws-lc` runs the Zig bench filtered to
  `BenchmarkRecordEncryptPrepared/.../1350` — the replay benches never run in
  the gate. Only a full `just bench` / `bench-capture` exercises them.
- **When it does run, errors are swallowed.** `src/bench/record_protection.zig:132`
  and `:135`: `replayHandshake(records, &out) catch unreachable;`. The bench
  binary is built `.optimize = .ReleaseFast` (`src/build/bench.zig:118`). If a
  future regeneration produces a fixture the replay cannot consume — someone
  regenerates via `zig build generate-replay-fixtures` after the generator's
  `.empty` pin is dropped, or hand-captures with the default hybrid policy —
  the mismatch surfaces as Finished-MAC failure or a ServerHello group error
  *inside* `replayHandshake`, which `catch unreachable` turns into a panic
  with zero context (Debug/ReleaseSafe) or undefined behavior (ReleaseFast).
  No fixture name, no hint that regeneration and replay must move together.
- Reverse direction is equally quiet: if the *replay's* pin is removed while
  the fixture stays classical, the client's own hello (hybrid share from the
  RNG, `.random` fixed but key_share not) re-keys the transcript and the
  failure is a bare Finished-verification error — the exact "polite path
  self-heals / wrong assertion trips" class AGENTS.md warns about.

**Fix direction (no code changed here):** make one *test* (not bench) replay
`openssl_replay.txtar` so the fixture is gated on every `zig build test`; and
replace the two `catch unreachable` with a contextual panic naming the suite.
The pins themselves are correct and well-commented — keep them.

### 2. The now-default hybrid first flight has zero pinned byte coverage anywhere

The reasoning in the golden comment (`src/test/handshake_wire_goldens.zig:211-215`)
is **airtight for the current API**: `kem_key` is generated inside
`startEncoded` via backend `kemKeygen` (`src/mlkem.zig:51`,
`src/hybrid_kex.zig:43`), `Config` has no KEM injection point, and
`mlkem.zig` exposes no seed-based keygen. So the comment is honest.

But it is not a law of nature — it is a missing API. FIPS 203 key generation
is deterministic from the (d, z) seed pair; a `mlkem.generateDeterministic`
or an injectable `ClientKeyPair` in `Config` would make the hybrid flight
byte-reproducible exactly the way `x25519.KeyPair.generateDeterministic`
already does for the classical half. Until that exists:

- Every byte-pinning artifact in the repo (wire goldens, OpenSSL replay
  capture, the PSK prefix-sharing test at `handshake_client_scenarios.zig:164-180`)
  pins `.empty`. The *default* path a real caller gets — which this commit
  just made the default — has no committed byte reference.
- This commit itself moved the hybrid share from *last* to *first* in both
  `supported_groups` and `key_share` (`src/client_hello.zig:404,453-457`).
  If the RFC 10024 share concatenation order (mlkem_first vs classical_first
  per group) or the extension ordering were wrong, only live interop would
  catch it; the in-memory default-policy test and `client_hello.parse`
  round-trip check presence of the group, not layout.
- The one-off in-memory handshake over the hybrid group is RNG-dependent, so
  it also pins no bytes.

**Recommended:** add a *shape* golden that is deterministic despite the RNG —
pin the exact offsets and lengths (extension order, key_share entry header,
1216-byte key_exchange, supported_groups order) of the default flight, even
though the share bytes vary. That catches the encoding-regression class
without needing seeded keygen. Longer term, seeded keygen closes it fully.

### 3. C ABI: `baskingspot_tls_client_start` documents no minimum out size and exports no size constant

`include/baskingspot_tls.h:120-129` says only "encode a ClientHello record
into out". There is no exported constant (grep for `MAX` in the header: none)
and no "out must be at least N bytes" line; the only signal is
`BASKINGSPOT_TLS_ERR_BUFFER_TOO_SHORT` at `:46`. `examples/c_client.c:66`
hard-codes `unsigned char out[16645]` (= `frame.max_wire_record_len`), which
a C consumer cannot discover from the header.

Before this commit a C consumer sizing `out` at 512 worked. After it, the
default client needs ~1700 bytes and such a consumer gets a runtime error
code with no doc to explain the number or the policy knob that changed it.
This fails loudly-ish (an error result) but *quietly to diagnose* — nothing
in the header says PQ is now default or that `.empty`-equivalent exists at
the C layer.

**Recommended:** export `BASKINGSPOT_TLS_MAX_RECORD_LEN` (or a
`baskingspot_tls_min_start_out_len()`) from the header and document the
default hybrid policy + how to opt out from C. The internal C ABI tests were
bumped to 2048 (`src/capi.zig:400`) — that covers the lib, not the consumer.

## Recommended

### 4. Docs drift: THREAT_MODEL.md still says hybrid is opt-in

`docs/research/THREAT_MODEL.md:16`: "X25519, P-256, opt-in P-384, and the
three **opt-in** RFC 10024 hybrid key exchanges." Stale after this commit;
it is a human doc (docs/research, not slop) and now contradicts
PRODUCTION_READINESS.md ("Proven, default on"), CHANGELOG, and
docs/content/_index.md. Everything else checked is consistent:
`docs/content/_index.md:190,688,702-710` updated; `integrations/tls-std/README.md`
doc-comments match `src/root.zig`; PRODUCTION_READINESS row updated in the
same change (spine discipline followed).

Also a numeric inconsistency inside the same commit: the commit message and
the `tls-nonblocking` test comment say the hello "grows by **1272** bytes",
CHANGELOG.md:41 says "**1216**-byte ML-KEM share". The key_exchange is
1184 (ML-KEM-768 pk) + 32 (X25519) = 1216; the hello delta including the
key_share/supported_groups entry headers is 1222. Neither printed number is
right for what it claims to measure — pick one and define it.

### 5. Buffer audit: remaining small buffers are deliberate, but the new hand-sized 2048s are a pattern trap

Audited `frame.max_wire_record_len` (16645), `ClientHandshake.max_out_len`
(= max_wire_record_len), `hybrid_kex.max_client_share_len` (1665 ≥
secp384r1_mlkem1024's 1616), `ServerHandshake.Storage` (2 × max_plaintext —
covers a hybrid ClientHello), `handshake_core.peer_share_storage_len`
(3 × max_client_share_len), conformance (`anvil_client.zig:119` uses
`max_out_len`; `tlsfuzzer_server.zig:226-227` uses max), integrations
(`tls-nonblocking`/`tls-std` use `max_wire_record_len` / 4096 write buffers),
examples, and C ABI. **No remaining buffer fails non-obviously.** The
[512]/[1024] buffers left in `handshake_server_scenarios.zig`,
`handshake_core_phases.zig`, `handshake_keys.zig`, and
`full_handshake.zig` all craft or replay *classical* fixtures on purpose.

Watch-item: the ~20 new `var out: [2048]u8` in the scenario tests (server
ServerHello/flight outs) have only ~380 bytes of headroom over a
secp384r1_mlkem1024 ServerHello record (~1663). They would fail with a loud
`BufferTooShort` today, but every future group bump means another sweep of
magic numbers. Replace `[2048]u8` with `max_out_len` / `OutBuffer` in tests
the same way `capi.zig` and conformance already do — that is the durable fix,
not the size.

### 6. Native gate: the premise in the task is wrong — quantify what it actually misses

`zig build test -Dcrypto=native` **does** run the ClientHandshake tests:
`src/test.zig` `refAllDeclsRecursive(tls)` pulls them in, and
`just check-native` runs the full suite in Debug, ReleaseSafe, ReleaseFast,
and `-Dcpu=baseline` (just/check.just:27-40). Verified locally: native main
binary 332 passed / 0 failed / 6 skipped (of 338), all green; the new
default-policy test (`ClientHandshake.zig:263`) does **not** skip on native
because native supports `x25519_mlkem768` (skip guards at :265, :3515, :4572
all pass for that group).

What native genuinely misses:
- `secp384r1_mlkem1024` paths (native lacks ML-KEM-1024) — the group-matrix
  tests at `ClientHandshake.zig:3506/4563` skip there.
- All live-peer interop (`interop.zig` openssl s_server/s_client,
  AWS-LC/BoringSSL gates).
- The replay fixture benches — which no backend's gate runs (see #1).

So the native gate is not the hole; the hole is that no gate anywhere runs
the replay, and no byte-pin anywhere covers the hybrid flight.

## Ignore

- The `.hybrid = .empty` pins themselves — correct, minimal, and commented at
  every site; deleting them is the trap, not keeping them.
- `negotiatedGroup()` — small, documented, cited in CHANGELOG and guide.
- The 16000→14000 identity resize in `tls-nonblocking` — the comment explains
  the record-boundary arithmetic; correct.
- `examples/c_client.c`'s 16645 — correct value; covered by #3's recommendation.
- CHANGELOG breaking-change entry — present, accurate, user-side voice.

## Unexplained observation (low confidence)

First `zig build test -Dcrypto=openssl` invocation after cross-backend cache
churn printed `1097 passed, 4 failed, 9 skipped`, then two immediate reruns
were fully green (`1101/0/9`, then `1102/0/9` of 1111). Could not reproduce
in two further runs; possibly a stale incremental-cache artifact rather than
a flake. If it recurs, `just flake-check` (just/check.just:200) is the
prescribed tool; do not chase it from this one data point.

---

## Top 3 risks

1. **Regenerating `openssl_replay.txtar` without both pins in lockstep breaks
   `just bench` as ReleaseFast UB via `catch unreachable`, and no CI gate
   would catch it before a human bench run.** (Finding 1)
2. **The default (hybrid) ClientHello has no byte-level pin anywhere**, so an
   encoding regression in the exact code this commit reordered fails only
   against live peers. Seeded keygen or a shape golden closes it. (Finding 2)
3. **C consumers have no documented or exported minimum out size** for
   `baskingspot_tls_client_start`; pre-PQ-sized buffers now fail at runtime
   with an error code the header gives no help interpreting. (Finding 3)
