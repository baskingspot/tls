# Round 2 — implementation review, `c722a52..bd93e63`

Reviewer: implementation-reviewer. Target: the two commits `7b3d72e` (kex follow-ups)
and `bd93e63` (bench replay), read as new code, plus verification of every fix the
triage (`docs/slop/reviews/2026-12-05-pqc-triage.md`) claims. Every claim below was
checked against the source and the RFC text, and settled with test runs and five
mutation checks where the repo's "seen it fail for the right reason" rule applies.
Note: commit `6bea765` (round-two follow-ups) and uncommitted edits landed while this
review ran; where they overlap a finding, that is stated explicitly.

Environment: macOS aarch64, Zig 0.17.0, OpenSSL 3.6.5 lane (devshell).

## Commands run

- `zig build test -Dcrypto=openssl` — 1108 passed, 0 failed, 9 skipped (1117).
- `zig build test -Dcrypto=openssl -Dcrypto-approved-only=true` — 1048/0/69.
- `zig build test -Dcrypto=openssl -Doptimize=ReleaseFast` — 1108/0/9.
- `just lint` — clean (zig fmt, ziglint, fixtures, docs-slop rule, conformance).
- Baseline `c722a52` suite in a scratch copy — 1101/0/9 (pre-delta green).
- Struct-size probe (module graph, this machine): `EstablishedSession` 808,
  `ServerHandshake` 19600 — identical before and after the delta.
- Mutation checks (scratch copies of `bd93e63`, never the working tree):
  1. Delete the two new core HRR checks → suite stays green (finding R1 below).
  2. Revert `supported_groups` hybrid-first order → `encode: hybrid group and
     key_share lead both lists` fails. S1's test is real.
  3. Pin client `Connected.group` to `.x25519` → both the in-memory default-policy
     test and the OpenSSL interop test fail. The connected-phase plumbing is guarded.
  4. Delete `provideServerHelloWithSecret`'s group recording → 4 core tests fail
     through `acceptClientFinished`'s `selected_group orelse return` backstop.
  5. Same mutation as (1) with the in-flight core-HRR tests present → the new
     "already-shared group is rejected" test fails (observed); the "unadvertised"
     test fails by construction (the accept succeeds where `expectError` demands an
     error). The in-flight tests guard the checks.

## First-round findings: fix verification

| Triage row | Verdict | Evidence |
| --- | --- | --- |
| R1 — `negotiatedGroup()` both roles + extraction | **Complete** | All four server ServerHello entry points record the group: `sendServerHelloStaged` (handshake_core.zig:3054), `provideServerHelloStaged` (:3121), `provideServerHelloWithSecret` (:3138, new), and HRR→CH2→SH re-enters `sendServerHello`. `provideServerHelloParsed` is called from exactly those three sites, and `acceptClientFinished` (:3613) carries `saved.selected_group` into `Connected.group`. Client: `ServerFlight.group` is set in the single construction site (:810) and copied into `Connected.group` at the single `.connected` site (:1380); the field has no default, so every flight literal must supply it (compile-enforced). Mutation checks 3 and 4 confirm the assertions guard both paths. |
| R2 — "every hybrid group" wording | **Complete** | `recommended_server_groups` (capabilities.zig:427-434) contains only the 768 hybrids on every branch; the P-384 reason is stated once, at the default. All eight doc sites updated consistently. |
| R3 — CHANGELOG server-side growth | **Complete** | Numbers check out: 1216-byte share; 1222 = 1220 (key_share entry) + 2 (supported_groups entry); 1120 server share; 1088 = 1120 − 32. |
| S1 — ordering fix untested | **Complete** | Mutation 2: reverting the order fails the new `client_hello.zig` test. |
| S2 — default policy never ran against a peer | **Complete** | Both interop tests ran green here; assertions use `.?` + `expectEqual`, so they cannot pass on null or a classical group. |
| S4 — wrong 1272 number | **Complete** | Nonblocking comment corrected. |
| S6 — core stays classical silently | **Complete** | `_index.md` paragraph is accurate: `ClientHandshake.Config.hybrid = .recommended` (ClientHandshake.zig:343), `ServerConfig.hybrid_groups` default, core starts classical until `offerHybrid()`/`supportHybrid()`. |
| O1 — fallback chain unguarded | **Complete** | The comptime assert fires exactly when a lane supports a hybrid group client-side but `HybridPolicy.recommended` resolves to `.empty` (a P-384-hybrid-only lane). |
| F1 — core accepted illegal HRR groups | **Partial → fixed in-flight** | See required finding 1. The enforcement itself is correct (below); at `bd93e63` it had zero test coverage. |
| footgun 1 — replay fixture ungated | **Partial at bd93e63, closed by 6bea765** | Gate, shared `replay_inputs.zig`, regenerated fixture, deterministic P-256 half: all in and green. But `section()` at bd93e63 (`src/bench/replay_fixture.zig:68-71`) still did an unchecked `@memcpy(out[0..bytes.len], …)` — ReleaseFast bench UB on an oversized regenerated capture — and the gate's provenance comment was inverted. Commit `6bea765` makes `section` fallible with a bounds check and fixes the comment. |
| footgun 3 — C ABI minimum out size | **Complete via 6bea765** | bd93e63 added the constant with a comment that mislabeled the 256-byte §5.2 allowance as "the AEAD expansion"; `6bea765` corrects the comment and adds the `frame.max_wire_record_len` lockstep check in `capi.zig` plus the `examples/c_client.c` runtime assert. |
| footgun 4 — THREAT_MODEL opt-in | **Complete** | Verified. |
| #246 | **Complete** | Per R1. |
| #247 — deferred P-384 | **Complete, with nits** | See findings 4-6. |
| Rejected S3 (tls-nonblocking has no knob) | **Agree with rejection** | `Client.init` takes the full `Handshake.Config`; `Server.Options.handshake` carries `hybrid_groups`. No change needed. |

## Focus questions, settled

**1. `negotiatedGroup()` across every phase transition.** No transition leaves
`Connected.group` unset or stale; each role has exactly one `.connected`
construction site and both copy a group that was set when the ServerHello was
accepted (client) or sent (server). HRR: during the retry window both roles report
null — the client's doc says "before the ServerHello is accepted", the server's says
"before it has one"; both are accurate, and the pending group is reachable via
`retryGroup()`/`preferredRetryGroup()`. Resumption, external PSK, and early data all
flow through `provideServerHelloParsed`, and this engine only offers `psk_dhe_ke`,
so a key share (and therefore a group) always exists; the `EstablishedSession`
doc's "always present" claim is honest. `provideServerHelloWithSecret` is fixed and
mutation-guarded. One asymmetry: the core `Server.negotiatedGroup()`
(handshake_core.zig:2412) has no doc comment while the client's does — optional
finding 10.

**2. `EstablishedSession.init` arity.** Exactly one caller exists —
`ServerHandshake.extractEstablished` (ServerHandshake.zig:404) — and every test and
integration reaches the type through it, so the arity change is compile-proven
everywhere. Size ceilings: measured on this machine, `EstablishedSession` is 808
bytes both before and after the delta — the 2-byte `NamedGroup` was absorbed by
padding — so the 808 ceiling and the 19640 server ceiling still hold with their
pre-delta margins. No ceiling-comment update was required. The header's "736 bytes
(Zig 0.15.2 aarch64-linux)" is a dated provenance marker, already stale before this
delta; optional finding 11.

**3. `KeyPairs.initDeferredWithP384` / `deriveP384`.** The redraw path mirrors the
P-256 #88 policy (`IdentityElement` → `generate()`, wipe-then-replace, `fresh`
zeroed by defer); the error switch is exhaustive (`fromSecret`/`generate` share
`p384.Error`); the null-`p384` early return inserts nothing into `derived`, so no
constructor claims a key it does not have *functionally*; `.p384` membership in
`Public` is read by exactly the three derive guards plus the client gate, and
`secureZero`'s clear-first-then-zero ordering (the optional-payload-fill hazard) is
directly tested with a derived-then-wiped `initDeferredWithP384` instance.
`ClientHandshake` still refuses deferred keypairs: `requireDerivedKeyPairs`
(ClientHandshake.zig:424-427) demands `derived == .full`, and every deferred
constructor produces `.empty` or partial. Three nits: findings 4, 5, 6.

**4. The HRR §4.1.4 checks.** Both conditions match RFC 8446 §4.2.8 exactly: (1)
selected_group must be in the original `supported_groups`, (2) it must not be in the
original `key_share`, both aborting with `illegal_parameter`. The Zig-level split
(`UnsupportedKeyShareGroup` / `IllegalParameter`) maps to the same
`illegal_parameter` alert (alert.zig:478, 484), matching the adapter's pre-existing
behavior. `waiting.offer` is the right snapshot: it is parsed from the encoded
ClientHello bytes themselves (`captureClientHello`, handshake_core.zig:641-670), so
it cannot drift from what went on the wire, and at HRR time it is still CH1's offer.
No legitimate HRR is rejected: the only advertise-without-share combination the
encoder can produce is a hybrid group with `initial_key_share = null` — precisely
the legal HRR target — and a hand-encoded CH is honored as parsed. A second HRR
still returns `unexpected_message` (:1186) per §4.1.4. The one real problem is test
coverage — finding 1.

**5. New tests.** All assert what they claim, none pass trivially: the ordering
test is mutation-verified; the interop tests cannot pass on null or classical; the
matrix tests pin the exact `derived` sets (including "HRR derives nothing" and
"P-384 costs nothing unless selected"); the classical-decline test uses
`firstFlightGroupForTest()` so it is honest in approved-only builds; the tls-std
round-trip asserts the group. The two default-policy interop tests hard-fail (by
design, not skip) against an OpenSSL without ML-KEM groups — fine for the pinned
3.6.5 devshell/CI, an environmental coupling to know about.

**6. Style.** Clean on error sets, ownership, and borrows; findings 7-9 below are
the deviations from the house bool/naming/docs rules.

## Findings

### Required

**1. The core HRR checks had no test coverage (security F1 fix unguarded).**
`src/handshake_core.zig:1201-1204` adds the §4.2.8 enforcement whose stated reason
is "the core is public, so it must too" — but every HRR *rejection* test lives in
the `ClientHandshake` adapter, which pre-validates with its own copy of the rule
(`validateHrrOffer`, ClientHandshake.zig:1066-1080) before the core is reached.
Mutation check 1: deleting both new `if`s from `bd93e63` leaves the full suite
green (1108/0/9, identical to unmutated). Per the repo's own rule ("a test is only
evidence if you have seen it fail for the right reason"), the F1 fix was not
evidence-backed at `bd93e63`.
*Status:* the uncommitted in-flight edits add exactly the missing tests
(`handshake core phases: HRR for an already-shared group is rejected` and
`… HRR for an unadvertised group is rejected`, calling
`handshake_core.Client.acceptHelloRetryRequest` directly). I verified the current
in-flight tree is green (1110/0/9) and, by mutation check 5, that the new tests
fail when the core checks are deleted. Land them. Two refinements while they are
in flight: (a) the already-shared test uses the classical first flight, so it runs
in every build including approved-only — good, that lane lost all its other HRR
acceptance tests to this delta (see finding 8); (b) the unadvertised test is
`hrrOfferable()`-gated and could run everywhere by targeting an unadvertised
classical group from `startClient`'s CH instead of requiring the hybrid
advertise-only setup.

**2. Land the post-delta follow-ups before pushing.** `bd93e63` shipped with:
(a) `replay_fixture.section`'s unchecked copy (ReleaseFast bench UB on an oversized
regenerated capture — the exact class footgun 1 was filed against),
(b) the gate test's provenance comment inverted (said the capture was recorded
against the *native* ClientHello; it is the libcrypto/openssl row, as its sibling
comment in `replay_fixture.zig` correctly states), and
(c) the C header comment mislabeling the 256-byte §5.2 allowance as "the AEAD
expansion", with no lockstep check tying the constant to `frame.max_wire_record_len`.
All three are already fixed in `6bea765`; nothing further to do except not lose them.

### Optional

**3. `acceptClientFinished`'s backstop returns mid-mutation** —
handshake_core.zig:3613 evaluates `saved.selected_group orelse return
error.UnexpectedMessage` inside the `.connected` literal, after `suite.update`,
`deriveResumptionMaster`, and four queue pushes have already run. The error is a
live backstop (mutation 4 fires it), so keep it — but hoist
`const group = saved.selected_group orelse return error.UnexpectedMessage;` above
the mutating statements so even the impossible path leaves the engine consistent.

**4. Stale `derived` field doc** — handshake_key_pairs.zig:25 still says "P-384 is
never deferred" and "a server can defer one", directly contradicting
`initDeferredWithP384` ninety lines below. *Status:* already fixed in the in-flight
edits ("can defer any of them… a null p384 has nothing to derive and is never
inserted"). Land it.

**5. `.full` now claims `.p384` for P-384-less eager constructors** — `init` and
`initWithP256` set `derived = .full`, which since this delta includes `.p384` while
`p384 == null`. No functional consequence (all readers treat "not derived" as the
signal; null-`p384` is separately gated by `supportsClassicalGroup`,
`supportsHybridGroup`, and `ServerConfig.validate`), but the set no longer means
"every present key is eager". This also makes the in-flight
`assert(keypairs.derived.contains(.p384))` tripwire in `hybrid_kex.zig` vacuous for
`init`-constructed pairs. Smallest honest fix: `init`/`initWithP256` set
`.init(.{ .x25519 = true, .p256 = true })` and `requireDerivedKeyPairs` checks those
two bits (the always-sent shares) rather than `.full`.

**6. The client-refusal test lacks an `initDeferredWithP384` row** —
ClientHandshake.zig:287-301 covers `initDeferredP256`, `initDeferred`, and a
hand-made partial; the new constructor is refused by the same `.eql(.full)` gate but
is not pinned to it. One array element.

**7. Bare-`bool` parameters in the interop helpers** — `default_policy: bool`
(interop.zig:969, 1343) is passed as a literal `true` at :310, the exact
"call site communicates nothing" case the AGENTS.md bool rule names. A named enum
(`policy_source: enum { configured, shipped_default }`) reads at the call site.

**8. Approved-only HRR coverage** — the delta newly skips 9 tests in that lane
(diffed skip lists, before/after); five of them are the only core/phases HRR tests
that previously ran there, leaving exactly one HRR test ("rejects already-offered
key_share group", adapter) running in approved-only. The in-flight already-shared
core test restores a second one. If that lane's HRR coverage matters, the
unadvertised-group test (finding 1b) can also be made build-independent.

**9. tls-std README's `Info` snippet is stale** — README.md:324-329 still shows the
struct without `group`; the real type gained it (root.zig:292-294). The README is a
human doc and now misdocuments the public shape.

**10. Core `Server.negotiatedGroup()` has no doc comment** — handshake_core.zig:2412,
while the client's accessor (:527-531) documents its null window. One sentence
mirroring the client's ("null before the ServerHello is sent") would also make the
`wait_client_hello2` null window explicit.

**11. `EstablishedSession` header's "736 bytes"** — dated Zig 0.15.2 measurement;
808 on this machine, unchanged by this delta. Pre-existing staleness, not this
delta's debt.

**12. Fuzz note** — the delta alters a public state-machine surface
(`acceptHelloRetryRequestStaged` now rejects more inputs); the stateful fuzz harness
pins classical (triage S5, open, `fuzz-engineer` owns it), so no fuzz target covers
the new checks either. The in-flight core tests are the near-term guard; when the
harness gains a default-policy scenario it should include an HRR-to-unadvertised-
group case.

**13. Drive-by, pre-existing (not this delta)** — `supportsHybridGroup`
(handshake_core.zig:2935) unwraps `self.keypairs.?` before the null check, so a core
server constructed without keypairs that asks about a P-384 hybrid panics instead
of returning false. The p384-hybrid rows make this reachable for the first time.

## Verdict

**Accept with required fixes** — the delta's code is correct against RFC 8446
§4.2.8/§4.1.4, the group plumbing is sound and (after the in-flight tests) guarded,
the sizes are unchanged, and the docs are materially better. The two required items
are: land the in-flight core HRR rejection tests (finding 1), and keep the
`6bea765` follow-ups in the push (finding 2). Everything else is optional polish.
