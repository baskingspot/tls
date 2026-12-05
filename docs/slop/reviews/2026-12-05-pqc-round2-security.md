# Adversarial security review, round 2 — delta `c722a52..bd93e63`

Date: 2026-12-05. Reviewer: security-reviewer (read-only pass, no PoCs, no edits).
Target: `/Users/matt/code/baskingspot/tls` @ `bd93e63` (clean working tree; two
commits: `7b3d72e` negotiated-group reporting + review follow-ups, `bd93e63`
replay fixture rework). Round-1 report: `2026-12-05-pqc-security.md`; triage:
`2026-12-05-pqc-triage.md`.

## Method and evidence basis

- Full delta read; surrounding machinery re-read at `bd93e63`:
  `handshake_core.zig` (HRR acceptance, both `deriveSharedSecret`s, selection,
  all three ServerHello paths, phase propagation), `handshake_key_pairs.zig`,
  `hybrid_kex.zig`, `client_hello.zig` (encoder + parser), `server_hello.zig`
  (KeyShare union + parser), `capabilities.zig`, `ClientHandshake.zig`,
  `ServerHandshake.zig`, `EstablishedSession.zig`, `integrations/tls-std`,
  `src/bench/*`, `build.zig`, `src/build/tests.zig`.
- Reproduced (test runs at `bd93e63`):
  - `zig build test -Dcrypto=native --summary all` — 334 passed, 0 failed,
    6 skipped (main module), 12/1 and 10/0 in the other two modules. 9/9 steps.
  - `zig build test -Dcrypto=openssl --summary all` — 1108 passed, 0 failed,
    9 skipped (of 1117). 12/12 steps.
  - `zig build test -Dcrypto=openssl -Dcrypto-approved-only=true --summary all`
    — 1048 passed, 0 failed, 69 skipped (of 1117).
  - Targeted filters on the built binaries (testingx `--filter`): all 36
    `HelloRetryRequest`-named tests (openssl), the core HRR accept legs
    ("hrr: both roles reset the transcript…", "HRR cookie echo and PSK
    rebinder", "HRR PSK continuity and retry binder verify"), both adapter
    rejection legs ("rejects already-offered key_share group", "rejects
    unoffered selected_group"), both RFC 10024 matrix tests (direct + HRR, now
    driving the P-384 leg through `initDeferredWithP384`), "default policies
    negotiate X25519MLKEM768 end to end", "client reports a classical group
    when the server declines the hybrid", "openssl replay: every captured suite
    completes the handshake", both new OpenSSL interop tests, and the native
    `deriveFor secp384r1`/`secureZero` unit tests — all pass; the classical
    already-shared rejection leg runs and passes on the approved-only row
    (8 of 10 `processHelloRetryRequest` tests skip there by design).
- Everything else is reasoned from source and marked as such.

## Verdict per assigned surface

1. **§4.1.4 HRR checks** — correct; no legitimate HRR wrongly rejected; both
   illegal shapes still rejected. One test-gap finding (Low 1).
2. **`negotiatedGroup()` reporting** — no disagreement path found. The reported
   group and the key-derivation group are the same value on every path, both
   roles, including HRR and the injected-ServerHello seams. No finding.
3. **`deriveP384` / zero-share steering** — no peer-steerable path to an
   all-zero share. One hardening asymmetry (Low 2) and a stale invariant
   comment.
4. **Replay fixture** — confirmed unreachable from library code and fuzz
   targets. No finding.

---

## Findings

### Low 1 — The new core §4.1.4 rejection legs have no direct test

**Evidence (reasoned from source + grep).** The fix for round-1 F1 is two
checks in `acceptHelloRetryRequestStaged` (`src/handshake_core.zig:1201-1204`):

```zig
if (!waiting.offer.groups.contains(selected_group))
    return error.UnsupportedKeyShareGroup;
if (waiting.offer.key_shares.contains(selected_group))
    return error.IllegalParameter;
```

Every core-level caller of `acceptHelloRetryRequest` in tests uses the *legal*
advertised-only hybrid group (`core_hrr_group = .x25519_mlkem768`,
`src/handshake_core.zig:6713-6725`; call sites `:5891, :6808, :7130, :7229`;
`src/test/handshake_core_phases.zig:177, :189, :464`). The two adapter tests
that assert these rejections — "processHelloRetryRequest: rejects
already-offered key_share group" (`src/ClientHandshake.zig:4474`) and
"rejects unoffered selected_group" — pass through the adapter's own
`validateHrrOffer`, which runs *before* the core call
(`src/ClientHandshake.zig:795` precedes `:802`). Deleting either new core line
therefore leaves the entire suite green on every backend row: no test asserts
`UnsupportedKeyShareGroup`/`IllegalParameter` out of the core HRR path.

**Impact.** The F1 fix can silently regress; the direct-core consumers it was
written for (the public `handshake_core.Client`) would lose the guard without
any signal. Not a code bug — the checks themselves are correct (below).

**Fix direction.** Two small core tests next to the existing retry-safe ones:
CH1 sharing X25519 → HRR(`.x25519`) must fail `IllegalParameter`; HRR for a
group absent from CH1's `supported_groups` must fail
`UnsupportedKeyShareGroup`; both must leave phase and transcript untouched
(the retry-safe shape at `src/test/handshake_core_phases.zig:160-192`).

**Suggested validation.** Mutation check per house rule: remove each line, see
the matching new test fail on the asserted error, restore.

### Low 2 — `writeClassicalPublic`'s P-384 arm lacks the `derived` assert; stale "P-384 is never deferred" invariant

**Evidence (reasoned from source).** `src/hybrid_kex.zig:225-237`: the
`.x25519` and `.secp256r1` arms assert `keypairs.derived.contains(...)` before
copying the public key; the `.secp384r1` arm checks only `p384 != null` and
copies. Before this delta the assert was unnecessary — no constructor produced
a deferred P-384 key (`handshake_key_pairs.zig`'s own invariant). The delta
adds `initDeferredWithP384` (`src/handshake_key_pairs.zig:86-99`), which
zeroes all three public keys, but leaves the field doc claiming the old
invariant: "P-384 is never deferred" (`src/handshake_key_pairs.zig:22-26`).
With a deferred P-384 keypair constructible, the only things keeping an
all-zero P-384 share off the wire are call ordering and adapter policy:

- Server: `sendServerHelloStaged` runs `deriveSharedSecret(group)` →
  `keypairs.deriveFor(group)` (`src/handshake_core.zig:3153`) before any
  public-key read (`serverKeyShare` at `:3052`, `hybrid_kex.encapsulate` at
  `:3155`). Traced; safe.
- Record-adapter client: `requireDerivedKeyPairs` panics unless
  `derived == .full` (`src/ClientHandshake.zig:425-431`); reproduced green via
  "init refuses deferred X25519 or P-256 keypairs" (`:287-302`).
- Direct-core client ignoring the documented server-only rule: CH1's
  standalone shares are encoded with no guard at all
  (`src/handshake_core.zig:1002-1006`), and a P-384 hybrid component via
  `prepareHybrid`/`prepareRetryHybrid` (`:1017-1032`, `:1769-1779`) hits the
  assert-free `.secp384r1` arm — silent zeros in **all** build modes, where the
  X25519/P-256 arms at least panic in Debug/ReleaseSafe.

**Impact.** Caller-misuse class only; shipped paths are correct by
construction. The asymmetry means the one component that can now be all-zero
in a legitimate struct is the one without a tripwire.

**Fix direction.** Add `assert(keypairs.derived.contains(.p384))` to the
`.secp384r1` arm — valid for every constructor state: eager constructors set
`.full`, deferred-then-derived pairs have `.p384` inserted, and the null case
is checked first. Correct the stale comment to name P-384 deferral.

**Suggested validation.** Existing "deriveFor secp384r1…" tests keep passing;
a Debug-build misuse test (deferred keypairs straight into a core client CH1)
trips the new assert. Unit-test proof suffices — no hunt.

### Informational — the native backend row executes none of this delta's handshake coverage

**Evidence (reproduced).** Native's test step is three modules
(`build.zig:168-216`): `test_native.zig` (primitives; the 340-test binary —
its `--list` contains no scenario/HRR entries), `test_native_core.zig`
(handshake_core.zig under a fixed three-prefix filter,
`src/build/tests.zig:39-42` — ran 13 tests; the HRR test names match none of
the prefixes), and `test_native_interop.zig` (Ed25519 filter). Native *has*
`x25519_mlkem768` (`src/capabilities.zig:64-70`), so `coreHrrOfferable()` is
true and the HRR/matrix/group-reporting tests would run if the modules were
included. They are not: `src/test.zig` (phases, scenarios, ClientHandshake) is
absent from the native step. This extends the already-filed "native never runs
`ClientHandshake.zig` tests" gap (triage, footgun-6 follow-up); this delta's
§4.1.4 checks, `negotiatedGroup()` reporting, and deferred-P384 matrix legs
land inside that blind spot. OpenSSL-row and approved-only-row coverage is
unaffected and green.

---

## Area 1 detail — §4.1.4 checks (`acceptHelloRetryRequestStaged`)

**No legitimate HRR is wrongly rejected.** `offer.groups` and
`offer.key_shares` are populated by parsing the actual ClientHello1 wire bytes
(`captureClientHello`, `src/handshake_core.zig:664-670`), so the checks track
what was sent, not what was configured. Hybrid shares insert only their hybrid
tag (`:670`); the classical component never pollutes `key_shares`. The hybrid
cross-component case the task calls out — CH1 shares `x25519_mlkem768`, HRR
requests `secp256r1_mlkem768` — is accepted: `key_shares` contains
`{.x25519, .secp256r1, .x25519_mlkem768}` and the retry tag is distinct
(`KnownGroup.fromNamed` is an explicit 1:1 switch,
`src/client_hello.zig:1637-1653`; no two NamedGroups collapse). The mirror
case — hybrid shared, HRR for its classical component — is rejected only when
a standalone share for that classical group really was sent, which is exactly
RFC 8446 §4.2.8's rule ("does not correspond to a group which was provided in
the 'key_share' extension", `docs/research/rfcs/rfc8446-tls13.txt:2735-2741`);
both failures map to `illegal_parameter` (round-1 `alert.zig` table), matching
the RFC.

The engine's own encoder always shares every classical group it advertises
(`include_p384` is `public_key_p384 != null`, `src/client_hello.zig:322`;
`writeSupportedGroups` `:395-409`), so for engine-encoded CH1s the only legal
HRR targets are advertised-only hybrid groups — precisely what the new core
tests exercise. A direct-core caller hand-encoding a CH1 gets checks bound to
its bytes, including the advertised-but-unshared classical case (still
accepted; the adapter tests "secp256r1 selected produces ClientHello2" and
"transcript collapse matches §4.4.1" pass through the new core checks).

**Both illegal shapes are still rejected, on every row.** Reproduced:
openssl row — all 36 `HelloRetryRequest`-named tests pass, including both
adapter rejection legs; approved-only row — 1048/0/69 with the classical
already-shared rejection running and passing (hybrid legs skip by design);
native row — no HRR execution (Informational finding above). Core accept-leg
tests ("hrr: both roles…", cookie echo, PSK continuity) pass with the new
checks active, on a retry to `x25519_mlkem768` whose classical component
(X25519) *was* already shared standalone — i.e., the checks correctly key on
the retry group's own tag, not its component.

**Checked and cleared:**
- Second HRR still rejected (`waiting.retry_group != null → UnexpectedMessage`,
  `:1186`), predates delta.
- Post-HRR ServerHello binding: cipher-suite equality and
  `parsed.key_share.group() != retry_group → IllegalParameter`
  (`validateServerHelloOffer`, `:773-786`) — unchanged, closes the "HRR says
  hybrid, SH says classical" swap.
- Unparseable CH1 → empty offer → all HRRs and all ServerHellos rejected
  (`:647-658`); fail-closed, consistent.
- Cookie-only HRR (no `selected_group`) remains rejected with
  `IllegalParameter` (`:1196`). Verified identical at `c722a52` via `git show`
  — pre-existing strictness, out of delta scope. RFC 8446 permits a
  cookie-only HRR (stateless DoS protection); a foreign server sending one
  gets an abort. Noted for completeness, not a delta finding.
- Nit: the new comment says "the HHR may only name" (`:1197`) — HRR.

## Area 2 detail — `negotiatedGroup()` reporting

**Client chain (single source).** `parsed.key_share.group()` is stored at
`wait_encrypted_extensions` (`:813`); `ServerFlight.group` is a required field
with no default (`:337-342`), carried by value through
wait_certificate/_verify/wait_finished/server_finished_verified, and copied
into `Connected.group` at `:1383`. Keys derive from the same `parsed` union in
`deriveSharedSecret` (`:744-772`; the `.kem` arm cross-checks
`kem_key.group == share.group`), *after* `validateServerHelloOffer` binds the
group to the offer and the retry group. The report cannot diverge from the
derivation group; a group-tag union makes the value self-consistent.

**Server chain (single local).** `sendServerHelloStaged` uses one `group`
local for `selectedGroup()` → `deriveSharedSecret` → `serverKeyShare` → encode
→ `selected_group = group` (`:3040-3076`). `ClientFlight.fromNegotiation`
copies it (`:2158`); `Connected.group = saved.selected_group orelse return
error.UnexpectedMessage` (`:3613`) — null is unreachable there because every
route into a client-flight phase passes `provideServerHelloParsed`, and all
three ServerHello paths set `selected_group` first (`:3054, :3121, :3138`).

**Injected-ServerHello seams.** `provideServerHelloWithSecret` (records the
parsed group, keys from caller-supplied `dhe`, `:3137-3139`) is module-private
(`fn`), reachable only from in-file tests — a peer cannot reach it. The public
`Server.provideServerHello` derives keys for the same parsed group it records
(`:3118-3121`), so report and keys stay consistent even under caller misuse of
that seam. The client's private `provideWithSecret` validates the offer binding
before recording (`:726-736`).

**Endpoints.** `EstablishedSession` is server-only; `extractEstablished`
asserts connected and passes `negotiatedGroup().?`
(`src/ServerHandshake.zig:399-408`), which at `.connected` reads
`Connected.group` (`src/handshake_core.zig:2412-2417`). tls-std's
`Info.group` unwrap sits under the documented "valid after connect or accept"
contract (`integrations/tls-std/src/root.zig:1162-1173`), same style as the
adjacent `cipherSuite()` unwrap. `Info` doc-comment points at
`capabilities.hybrid_groups` for the classical-refusal check.

**Reproduced.** "default policies negotiate X25519MLKEM768 end to end"
(asserts client+server connected reporting *and* post-extraction
`EstablishedSession` reporting), "client reports a classical group when the
server declines the hybrid" (the downgrade-detection path), and both new
OpenSSL interop tests asserting `.x25519_mlkem768` against real `openssl
s_server`/`s_client` — all pass on the openssl row. An application's
post-quantum policy check on this API is sound on every traced path.

## Area 3 detail — `deriveP384` and zero-share steering

**No steering path.** Server selection requires a retained peer share for the
group (`peerShare`, `:2961-2966`; `selectedGroup` `:2893-2907`); the only
ServerHello producer derives the deferred key before encoding (above); failure
is fail-closed (`MissingP384KeyPair`/`LibcryptoFailed` propagate, staged state
discarded). `supportsClassicalGroup` gates classical P-384 on keypair presence
(`:2927-2931`); `supportsHybridGroup` gates the 1024 hybrid on the same
(`:2933-2938`). The `self.keypairs.?` unwrap inside `supportsHybridGroup` is
reachable only when `hybrid_groups` is non-empty, which requires
`supportHybrid()` with non-null keypairs (`:2294-2301`); `Server.init`
defaults both empty (`:2221, :2230`) and nothing clears keypairs mid-life.
Pre-existing, unreachable in practice — noted, not a finding.

**Redraw cannot reuse a rejected scalar.** `deriveP384`
(`src/handshake_key_pairs.zig:149-161`): on `IdentityElement` it draws an
independent `p384.KeyPair.generate()` (bounded per the "generateRetry retries…
to the bound" tests), wipes the rejected keypair *before* replacement
(`secureZero` at `:158`), and wipes the local copy after. On generate failure
the error propagates with the caller's scalar intact for a later retry — no
reuse either way. The share written afterwards and the derived secret are the
redrawn pair (`deriveSharedSecret` ordering), consistent.

**hybrid_kex zero-key handling.** Peer all-zero classical shares die at parse
(SEC1 `0x04` prefix checks, `src/client_hello.zig:1770, :1776, :1786-1790`;
length-exact) or at the backend identity-element check (round 1, both
backends). Own zero shares: guarded for X25519/P-256 by assert — the P-384 gap
is Low 2.

**Reproduced.** "deriveFor secp384r1 matches the eager keypair and is
idempotent", "deriveFor secp384r1 replaces an invalid scalar with a fresh
draw", "secureZero zeroes all secret material" pass on native; both RFC 10024
matrix tests now run the `secp384r1_mlkem1024` leg through
`initDeferredWithP384` (`src/test/handshake_server_scenarios.zig:10225-10237,
:10288-10300`) and pass on openssl, direct and through HRR.

## Area 4 detail — replay fixture reachability

`replay_fixture.zig` importers: `src/bench/record_protection.zig` (bench
binary) and `src/test/openssl_replay_gate.zig` (test module via
`src/test.zig:52`). `replay_inputs.zig` importers:
`src/bench/generate_replay_fixtures.zig` and `src/bench/rfc8448.zig`
(bench-local). `src/root.zig` exports no bench module; no fuzz target
(`handshake_stateful_fuzz.zig`, `fuzzHandleRecord`, `fuzzHandshakeReader`, the
x509/certificate differentials) imports either file (grep-verified).
`insecure_no_chain_anchor = true` exists only inside
`replay_fixture.replayHandshake` — unreachable from library code paths and
from every fuzz target. Confirmed.

The rework also closes triage footgun 1 properly: the replay helper bounds the
copy (`error.BufferTooShort`, `src/bench/replay_fixture.zig:46-48`) and the
bench replaces `catch unreachable` with a contextual `std.debug.panic`
(`src/bench/record_protection.zig:100-112`), removing the ReleaseFast-UB on a
bad capture. Gate reproduced: "openssl replay: every captured suite completes
the handshake" passes on the openssl row; `captureMatchesBackend()` scopes it
out on native by the signature-scheme list, as documented.

## Narrow-type arithmetic (#72 class)

The delta adds no parser bounds arithmetic: the HRR checks are set membership;
`handshake_key_pairs.zig` has no length math; `replay_fixture.zig:46` compares
`usize`. No new instances.

## whitehat-hacker bar

Nothing in this delta meets it. The strongest candidate (Low 2) is a missing
defense-in-depth assert behind a documented caller rule; its proof is a unit
test, not a hunt. If a hunt is wanted regardless, the only plausible scope is
"direct-core `Client` fed deferred keypairs emits all-zero shares" — attack
class: caller-contract misuse at a public API; surface:
`handshake_core.Client.startEncoded`/`sendClientHello2`; trust boundary:
direct-core consumer. That is the same consciously-accepted boundary as #136's
`initDeferred` design, so I would not queue it.

## Residual risks

- Low 1 leaves the F1 fix regression-prone until the two core tests land.
- The native row blind spot (Informational) means backend-divergent behavior
  in HRR/group-reporting would be caught only by libcrypto rows today.
- The cookie-only-HRR rejection (pre-existing) is the one RFC-shape a stock
  build refuses; worth tracking if stateless-HRR servers (e.g. QUIC-style
  address validation ported to TCP TLS) matter to consumers.
