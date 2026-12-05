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
| #246 | Implemented (see R1 row). |
| #247 | `KeyPairs.initDeferredWithP384`, `.p384` in `Public`, `deriveP384` with the redraw rule; matrix test now runs the P-384 hybrid through the deferred constructor. |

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

## Left open

- **impl S5 — the stateful fuzz harness pins classical.** Filed for
  `fuzz-engineer`; adding a default-policy scenario is a fuzz-surface change,
  not a review nit.
- **security F4 (informational) — HRR cookie is a borrowed slice across two
  core calls.** Documented behaviour consistent with the borrow model; a
  bounded copy would remove the two-call span. Not changed here.
- Native `ClientHandshake` test coverage, above.
