# Conformance roadmap

This document tracks protocol and conformance features that are **not** part of
the supported ztls surface. It exists so that "not implemented" is a documented,
bounded decision with explicit prerequisites and acceptance criteria, not an
unlabeled hole.

Read alongside `CORRECTNESS.md` (what is supported and how it is proven),
`DESIGN.md` (testing strategy), and `PROVIDER_INTERFACE.md` (backend seams for
groups/suites/PQ).


## HelloRetryRequest (formerly #1)

#1 was closed; in-memory HRR for both roles plus TLS-Anvil HRR coverage is in
the supported surface. The acceptance criteria below describe what was
implemented and remain as the historical record.

**Acceptance criteria (implemented):**
- Server emits HRR selecting a supported group when the client offers only an
  unsupported one, and completes the handshake on the retried ClientHello.
- Client consumes one HRR, retries, and rejects a second HRR with
  `unexpected_message`.
- Transcript hash uses the `message_hash` synthetic for ClientHello1; verified
  against OpenSSL interop in both roles.
- tlsfuzzer HRR conversations added to `conformance/` and gated in `just ci`.

**Residual:** none for the core HRR path. OpenSSL forced-HRR interop in both
directions runs in CI (`src/test/interop.zig`).

---

## NewSessionTicket issuance / consumption / storage (formerly #2)

The protocol surface includes client parsing and cache derivation plus explicit,
allocation-free server issuance. The caller owns opaque ticket identity,
persistence, expiration, rotation, replay policy, fresh `ticket_age_add`
generation, and client-auth continuity. See `PRODUCTION_READINESS.md` for the
canonical status and remaining gaps.

**Conformance shape:** client ticket state records identity, nonce, lifetime,
`ticket_age_add`, and issuance time; expiry is enforced against
`ticket_lifetime`; server issuance is exercised through resumption and OpenSSL
interop.

---

## PSK / resumption (formerly #2)

#2 was closed; client derives `resumption_master_secret`, surfaces NST, emits a
PSK ClientHello with binder, and verifies an inbound binder; the server selects
PSK and verifies the binder. In-memory PSK resumption and OpenSSL interop are
CI-gated. Prerequisites captured the work-edges at the time.

**Residual:** tlsfuzzer lockstep resumption conversations are gated by the
lockstep runner, with broader TLS-Anvil coverage tracked in the dedicated
workflows.

---

## 0-RTT / early data

The 0-RTT accept-path is implemented: the client offers early_data + derives
the client_early_traffic_secret + sends 0-RTT data (`sendEarlyData`); the
server derives the early traffic key from the selected PSK + ClientHello
transcript, decrypts 0-RTT records, and enforces max_early_data_size. The
server emits the early_data extension in EncryptedExtensions when accepting
(RFC 8446 §4.2.10). The client sends EndOfEarlyData under the early traffic
key after the server Finished and before its own Finished when the server
accepted, and does not send it when the server declined (RFC 8446 §4.5). The
server expects and decrypts the client's EndOfEarlyData with early_rx before
the client Finished. Reject-path tests cover max_early_data_size exceeded,
no-PSK early data, server-declined 0-RTT, and client rejection of server-sent
EndOfEarlyData. OpenSSL 0-RTT interop is CI-gated (ztls client → openssl
s_server with `-early_data`).

**Residual:**
- Anti-replay is the caller's job: ztls does not own a global replay cache
  (Sans-I/O cannot). The caller must implement replay-safe policy (single-use
  tickets and/or a bounded replay window). No replay-of-early-data test exists
  because ztls does not own a replay cache.
- 0-RTT is disabled by default (`offer_early_data=false`).
- TLS-Anvil/tlsfuzzer 0-RTT coverage is not yet CI-gated.

---

## Extension negotiation hardening (formerly #5)

#5 was closed; the acceptance criteria below describe how new extensions should be
adopted. Until each candidate extension lands, "ignored" is the documented
behavior.


**`record_size_limit` (RFC 8449): implemented for both roles (#238).** Client
and server configuration negotiate the extension, connected record paths enforce
inbound and outbound limits across KeyUpdate epochs, fragmented server flights,
and fragmented client second flights with client auth cover the boundary
behavior. The client reassembles a post-handshake `NewSessionTicket` or
`KeyUpdate` split across records when a caller buffer is bound; without one it
fails with `error.UnexpectedEof`. OpenSSL 3.5.x
does not answer the extension; the OpenSSL interop test asserts the negotiated
state rather than claiming the offer is honored, and no third-party RFC 8449
peer interop is gated. The nonblocking server also accepts sub-16 KiB caller
buffers: compliant peers can be held to an 8 KiB ring, while a caller-owned
overflow pool handles legal larger records from peers that do not implement RFC
8449. Overflow slots are acquired only once the small ring is full; callers
must still enforce a per-connection deadline because a peer that fills the ring
can hold a slot until the record completes or teardown.

**Scope decision:** `max_fragment_length` (RFC 6066) remains outside the
supported TLS 1.3 surface. Its TLS 1.2-era semantics do not justify
implementation before resumption, client auth, and provider work. TLS-Anvil
skips for this extension cite the decision (#34).

**Acceptance criteria (per extension adopted later):** parse + emit + negotiation
fallback tested; unknown/duplicate handling tested; tlsfuzzer coverage where the
suite exercises it. Until adopted, "ignored" is the documented behavior.

---

## Post-handshake messages beyond KeyUpdate (formerly #23)

#23 was closed once KeyUpdate (done) and post-handshake auth are accounted for.


**Prerequisites:** client cert auth (formerly #4) for post-handshake auth;
otherwise no remaining post-handshake message types are in scope.

**Acceptance criteria:** covered by the client-auth criteria below; no separate
work item once KeyUpdate (done) and post-handshake auth are accounted for.

---

## Client certificate authentication (formerly #4)

#4 was closed; client certificate authentication is implemented in both
directions. The prerequisites and acceptance criteria below describe what was
needed and the work-edges that were cleared.

**Acceptance criteria (implemented):**
- Mutual-auth handshake interops with `openssl s_server -Verify` and
  `openssl s_client -cert` in both roles.
- Missing/invalid client cert produces the correct alert
  (`certificate_required` / `bad_certificate`).
- RFC-cited unit tests for CertificateRequest parse/emit and client
  CertificateVerify.
- EKU/KU enforcement is live; defensive scheme-mismatch tests cover the
  offered-scheme contract.

---

## RFC 10024 hybrid named groups

The named-group abstraction and KEM seam are described in
PROVIDER_INTERFACE §3. X25519MLKEM768 (`0x11ec`), SecP256r1MLKEM768 (`0x11eb`),
and SecP384r1MLKEM1024 (`0x11ed`) use backend-provided pure ML-KEM primitives
with ztls-owned hybrid composition. `PRODUCTION_READINESS.md` is the authority
for current evidence and status.

**Acceptance criteria:**
- Group negotiation and HRR cover all three groups, including selected-group-
  only ClientHello2 key shares and transcript collapse.
- Both ztls roles interoperate with an independent OpenSSL peer for every
  group, proving exact key-share layout and matching traffic secrets.
- The pinned upstream tlsfuzzer ML-KEM driver covers sanity, each group, HRR,
  malformed ML-KEM coefficients, truncated/padded shares, and invalid NIST
  point formats. The CI lane uses its bounded `--no-fuzz` matrix (35
  conversations); exhaustive coefficient fuzzing remains an explicit manual
  mode rather than a per-change gate.
- OpenSSL, AWS-LC, and BoringSSL backend lanes exercise the same handshake
  matrix; FIPS identities advertise no hybrid group.
- Explicit unsupported or malformed configuration fails closed rather than
  silently downgrading to classical key exchange.

TLS-Anvil does not currently catalogue RFC 10024. The upstream tlsfuzzer driver
is the external malformed-wire oracle; the OpenSSL matrix is the independent
bidirectional traffic-key oracle.

---

## Wycheproof boundary-vector policy

Current Wycheproof tests live in `src/test/wycheproof.zig` and exercise ztls wrapper
behavior at the libcrypto boundary: X25519 normal and low-order public keys,
AES-GCM AAD/tag plumbing, and ChaCha20-Poly1305 AAD/tag plumbing. ztls does not
implement those primitives, so mirroring full primitive vector suites is not a
current readiness gate.

Expand Wycheproof coverage when the ztls wrapper surface grows: new named
groups, new AEAD suites, new signature schemes, or a second libcrypto-family
backend. Track that expansion in the feature/provider issue that grows the
surface, so vector scope follows actual API risk instead of becoming standalone
conformance busywork.

---

## External runners — TLS-Anvil, tlsfuzzer lockstep, BoGo shim

These broaden matrix coverage. Their value scales with the feature surface
above; early runs mostly exercise features ztls intentionally does not
implement.

**TLS-Anvil:** Java/JUnit runner. Server and client workflows are wired outside
PR `just ci`; #48 closed the client runner, #49 closed both-endpoint accounting,
and #52 classifies DSA-root TLS 1.3 certificate parameter failures as visible
`expected_failed` rows rather than skips or passes. Remaining disabled rows map
to feature issues or explicit TLS 1.2/DTLS/out-of-scope decisions.

**tlsfuzzer lockstep:** tighter request/response stepping than the current
conversation harness. The current conversations run deterministically under
`just conformance/tlsfuzzer` and are gated by `just conformance/ci`.

**BoGo shim:** BoringSSL's `runner` driving a ztls shim over a CLI/stdio
protocol is durably deferred in `BOGO_DEFERRED.md`. The 2026-06 scaffolding
(`conformance/src/bogo.zig`, `bogo-fetch.sh`, `run_bogo.sh`, and
`bogo-skip-list.json`) was removed in PR #21 because it was a non-functional
stub. Re-entry requires the acceptance bar in `BOGO_DEFERRED.md`: pinned
runner source, a real dual-role shim, GitHub-issue skip accounting, strict
report gating, and a manual/scheduled workflow outside PR `just ci`.

---

