# Triage — 2026-12-05 PQC review round

Four reviewers ran against c722a52. Their reports sit beside this file.
This is what was accepted, rejected, and left open.

## Accepted and fixed in this working tree

| Finding | Fix |
| --- | --- |
| impl R1 / security F3 — `negotiatedGroup()` was null at `.connected` and after extraction; the client had none | `Client.Connected.group`, `Server.Connected.group`, `Client.negotiatedGroup()`, `ClientHandshake.negotiatedGroup()`, `EstablishedSession.group` + accessor, `tls-std` `Info.group` / `ServerEngine.negotiatedGroup()`. Tests assert `.connected` and post-extraction. |
| impl R2 / security F2 — "every hybrid group the backend implements" is false (no `secp384r1_mlkem1024`) | Wording corrected in `capabilities.zig`, `ServerHandshake`, `tls-std` source and README, CHANGELOG, `_index.md`, `PRODUCTION_READINESS.md`, `THREAT_MODEL.md`. The P-384 keypair reason is stated once. |
| impl R3 — CHANGELOG omitted the server-side ServerHello growth | CHANGELOG now gives both roles: 1216-byte client key_exchange (1222-byte record delta) and 1120-byte server share (1088-byte delta). |
| impl S1 — ordering fix untested | `client_hello.zig` test pins the leading group in both lists, the 1216 length, the share bytes, and the total 1447-byte hello. Reverting the order fails it. |
| impl S2 — default policy never ran against a real peer | Two interop tests: default client vs `openssl s_server`, and default server vs `openssl s_client`, both asserting the negotiated group. |
| impl S4 — wrong 1272-byte number | Corrected to 1216 / 1222 in the nonblocking test and the changelog. |
| impl S6 — core layer stays classical silently | `_index.md` says so next to the defaults, with the `offerHybrid` / `supportHybrid` calls named. |
| impl O1 — recommended fallback chain unguarded | Comptime assert: if any hybrid group is supported for clients, `HybridPolicy.recommended` is non-empty. |
| security F1 — core accepted an HRR for an advertised-but-shared or unadvertised group | `acceptHelloRetryRequestStaged` now enforces RFC 8446 §4.1.4. Core HRR tests retry an advertised-only hybrid group instead of a shared classical one. |
| footgun 1 — replay fixture ungated; a bad regeneration was ReleaseFast UB | `replay_fixture.zig` shared by bench and a new gate test in `just test`; contextual panic; fixture regenerated. The real bug was worse than reported: the replay client's P-256 share was drawn from the RNG, so the capture could never replay. Both sides now use `replay_inputs.zig` with a fixed P-256 key. |
| footgun 3 — C ABI had no minimum out size | `BASKINGSPOT_TLS_MAX_RECORD_LEN` plus a note on the post-quantum default and the absent C opt-out. |
| footgun 4 — THREAT_MODEL still said opt-in | Fixed. |
| #246 | Partial (see the correction below). |
| #247 | Implemented; the property test arrived in round two (see below). |

## Rejected, with evidence

- **impl S3 — "tls-nonblocking has no hybrid knob".** It does. `Client.init`
  takes a full `Handshake.Config` (the `.hybrid` field lives there), and
  `Server.Options.handshake` is a `Handshake.ServerConfig` whose
  `hybrid_groups` now defaults to the recommended list. No code change needed.
- **footgun 6 — "the native gate does run the ClientHandshake tests".** It does
  not: `src/test_native.zig` imports primitives only, and adding the gate there
  pulls `root.zig`'s test surface into a build that cannot satisfy it
  (reproduced: RSA-PSS tests fail with `RsaUnsupported`). The hole this exposes
  is different and was filed: native never runs `ClientHandshake.zig` tests.

## Round two

Four reviewers audited `c722a52..bd93e63`; reports are
`2026-12-05-pqc-round2-*`. Their findings, and what happened to each:

| Finding | Outcome |
| --- | --- |
| impl/security: the core §4.1.4 checks had no direct test; deleting either left the suite green | Two core tests added; mutation-checked in both directions (`found .x25519`, `found .secp384r1`). |
| impl: the P-384 deferral claim was untested — deriving P-384 on every call left the suite green | The hybrid matrix now configures a P-384 secret in **every** case and asserts only the selected component derives. Re-running the mutation fails both matrix tests. |
| evidence: the replay capture "could never replay" was wrong, and "no gate ever ran it" was wrong | Corrected here and in the commit record: the capture worked when recorded (2026-05-31), broke when the first flight gained a P-256 share (2026-07-04), and `check-memory` did run it — with `catch unreachable` and line counting hiding the failure. `docs/research/PERFORMANCE.md` now flags the affected captures; `docs/slop/EVIDENCE.md` got an entry. |
| evidence: `captureMatchesBackend()` does not skip the bench on native; it fails it | `return b.skip()`. A native bench run no longer exits 1. |
| impl: `init`/`initWithP256` set `derived = .full`, which now claims a P-384 key that does not exist | `derived` means "every present key is derived". New `allPublicKeysDerived()` replaces the `.full` comparison, and `KeyPairs.useP384()` replaces direct field assignment. |
| impl: `acceptClientFinished` evaluates its null backstop after mutating | Hoisted above the queue pushes and phase change. |
| impl: `supportsHybridGroup` unwrapped `keypairs` before checking null | Returns false instead. |
| impl: bare-bool `default_policy` in the interop helpers | Named `PolicySource` enum. |
| impl: approved-only lost its HRR acceptance coverage | The unadvertised-group rejection test now runs on every lane (it uses a classical first flight); the acceptance tests still skip there because the build has no hybrid group. |
| footgun: C constant would rot | Runtime getter + an assertion in the C ABI example, so `capi-ci` gates it. |
| footgun: `section()` unchecked copy | Returns `BufferTooShort`. |
| footgun: gate provenance comment said native | Says openssl, with the regeneration command. |
| evidence: #246 was marked implemented but two acceptance criteria are unmet | Corrected below. #247's evidence claim corrected in the issue comment. |
| evidence: CHANGELOG stale bullet, wrong "on every connection" wording, missing breaking entries | Fixed. |

## Issue status after round two

- **#246 — partial.** Connected-role reporting and the classical-fallback
  detection are met and mutation-checked. Not met: a resumption test for the
  reported group, and the optional `requireHybrid` policy knob. The issue stays
  open; the knob is a decision for Matt, not a mechanical follow-up.
- **#247 — implemented, keep open until the property test is reviewed.** The
  matrix mutation is now red for "derive P-384 on every call". No performance
  claim may cite it: no capture ships.
- **#248** — fuzz the default-policy first flight (filed from round one).
- **#249** — native never runs `ClientHandshake.zig` tests (filed from round
  one; reproduced by two reviewers independently).

## Left open

- **impl S5 — the stateful fuzz harness pins classical.** Filed as #248 for
  `fuzz-engineer`; adding a default-policy scenario is a fuzz-surface change,
  not a review nit.
- **security F4 (informational) — HRR cookie is a borrowed slice across two
  core calls.** Documented behaviour consistent with the borrow model; a
  bounded copy would remove the two-call span. Not changed here.
- Native `ClientHandshake` test coverage, above — #249.
- Resumption does not pin `negotiatedGroup()` in a test (#246).
