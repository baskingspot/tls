# Production readiness

This page answers one question: what does tls actually do, and what proves it?

It is not a release note and not a roadmap. Tags through v0.9.0 exist, but the
API is not frozen. The claims below bind to the commits that produced their
evidence; a later commit inherits nothing automatically.

## The claim

`tls` is in production use as a Sans-I/O TLS 1.3 engine. The last qualified
candidate is `8814f1e55642a7ce73841779ca0b25e530d31ef8`. It passed the
conformance, consumer, resource, and recovery gates, and two downstream
consumers run it.

Qualification is per commit and per profile. It does not travel to a later
commit because the branch moved.

**Warning: the default `native` backend is for development and iteration. It is
not yet for production use.** No independent security review exists for native.
The only committed comparison against libcrypto measures AES-256-GCM seal/open
over a keyed context on `launchpad` (Neoverse-V3) at revision `94957db`; native
is 5.07-5.55x slower at 4 KiB and 16 KiB, and the capture predates the current
crypto revision. Production builds must select `-Dcrypto=openssl` or
`-Dcrypto=aws-lc`.

The `tls` private-key loaders do not accept passwords, so encrypted PEM fails on
every backend (#114). A native server needs an ECDSA P-256/P-384, Ed25519,
ML-DSA, or RSA credential. Native loads Ed25519 keys, verifies Ed25519 chain
signatures, and signs and verifies Ed25519 CertificateVerify. It loads ML-DSA
keys from a seed-only PKCS#8, signs and verifies ML-DSA CertificateVerify, and
hedges with the entropy seam. It loads RSA private keys and signs RSA-PSS
CertificateVerify.

## What works, and how it is known

| Surface | Status | What the status rests on |
|---|---|---|
| TLS 1.3 handshake, client and server | Proven | In-memory handshakes and OpenSSL interop in both directions, in CI |
| Record layer, framing, alerts, `close_notify` | Proven | RFC 8446 §5 tests, fuzz targets, and tlsfuzzer |
| Client and server RFC 8449 `record_size_limit` | Proven | ClientHello/EncryptedExtensions boundary tests, inbound/outbound and KeyUpdate enforcement in both roles, 64/512-byte flight fragmentation and retry, resumption-epoch early data, and OpenSSL interop |
| Certificate chains, hostname verification, leaf policy | Proven | Chain and policy tests, name-constraint fixtures, and TLS-Anvil |
| AES-128-GCM, AES-256-GCM, ChaCha20-Poly1305 | Proven | Record tests and OpenSSL interop for each |
| Default `native` crypto backend | Partial | ECDH, ECDSA, ML-KEM-768, RSA PKCS#1 v1.5 and RSA-PSS chain verification, and RSA-PSS CertificateVerify match libcrypto. Native client/server examples exchange application data in memory and over TCP. The in-memory server loads its P-256 key from a PKCS#8 PEM file. Native loads unencrypted P-256/P-384 (and P-521 where the compiled fastp engine backs it) PKCS#8 and SEC1 keys from PEM and DER, RSA private keys from PEM and DER, and Ed25519 seeds from PKCS#8. Native tests cover verified chains, hostname rejection, untrusted anchors, RSA-signed ECDSA chains, RSA-PSS-signed RSA chains, RSA-PSS CertificateVerify signing and verification with SHA-256/384/512, Ed25519 CertificateVerify in memory and against OpenSSL in both directions, P-384 ECDH, P-384 CertificateVerify, P-521/SHA-512 chain and CertificateVerify, all three RFC 10024 hybrid groups, and both standalone ML-KEM groups. Captured Google, Cloudflare, and example.com chains verify through their RSA issuer roots. All 777 RSA PKCS#1 v1.5 and 428 RSA-PSS Wycheproof cases match the expected results. Captured signatures match libcrypto on acceptance and tamper rejection. Native ECDH and ECDSA reject malformed P-256 and P-384 points. A foreign ServerHello with those points receives an exact `illegal_parameter` alert. Encrypted PEM remains unsupported on every backend. Local end-to-end tests complete a handshake over a `ServerHello` whose `legacy_version` reads 0x0301 while `supported_versions` selects 0x0304, and feed an unknown extension inside a post-handshake `NewSessionTicket` while application data keeps flowing. Native TLS-Anvil client feature extraction detects TLS 1.3. A targeted RFC 8446 client run finished all 65 test runs: 35 strictly succeeded, 2 conceptually succeeded, 2 partially failed, 26 disabled, and 0 fully failed, with zero unexpected results. The partial classes were `SupportedVersions.invalidLegacyVersion` and `NewSessionTicket.ignoresUnknownNewSessionTicketExtension`, and all twelve failing cases across them carried `CERTIFICATE.ROOT = DSA`; the RSA-root and ECDH_ECDSA-root combinations in those same rows, including `RSA_PSS_RSAE_SHA512`, strictly succeeded (#52). The matching native server run finished all 73 test runs: 43 strictly succeeded, 30 disabled, 0 partially or fully failed, and 0 unexpected results across 247 executed cases. |
| X25519 and P-256 key exchange | Proven | Handshake tests and OpenSSL interop |
| P-384 key exchange | Proven, opt-in | Bidirectional OpenSSL interop on every non-FIPS libcrypto backend. Native conformance covers client-side P-384 key exchange against OpenSSL. |
| RFC 10024 hybrid groups | Proven, default on | `ClientHandshake` shares `x25519_mlkem768` and `ServerConfig` answers both ML-KEM-768 hybrids (the P-384 hybrid is opt-in because it requires a P-384 keypair); an in-memory default-policy handshake reaches application data over the hybrid group. The upstream tlsfuzzer matrix covers all three groups on OpenSSL, AWS-LC, BoringSSL, and native; the libcrypto lanes also run OpenSSL `s_server`/`s_client` interop. Native's ML-KEM-768 differential compares against OpenSSL, and its every-advertised-PQ-group handshake matrix covers all three hybrids and both standalone ML-KEM groups. Both roles report `negotiatedGroup()` once connected, and the server's group survives `extractEstablished()` as `EstablishedSession.negotiatedGroup()`; the C ABI does not expose it. A server also reports the groups a ClientHello advertised through `peerOfferedGroup()`, including after a `KeyExchangePolicyRejected` refusal rolled the handshake back (#261). A resumed handshake reports the group it used. A client with `classical_fallback = .reject` fails a classical ServerHello with `ClassicalKeyExchangeRejected` and `handshake_failure` before key derivation. An approved-only build ships no hybrid group, so both defaults resolve to classical there. One in-memory test (#260) completes an authenticated handshake over every PQ group the build's capability row lists, with both roles restricted to that group, so a lane whose linked provider cannot answer a listed group fails; the capability queries themselves remain build policy, not a provider probe. |
| Standalone ML-KEM groups (#258) | Partial, opt-in | `mlkem768` (`0x0201`) and `mlkem1024` (`0x0202`) use the draft-ietf-tls-mlkem §4 raw KEM secret, exact `pk`/`ct` share lengths, and `illegal_parameter` for a wrong-length server ciphertext. In-memory client/server handshakes cover both groups where supported, pure-KEM preference ahead of hybrids, and ML-KEM-1024 HelloRetryRequest. OpenSSL `s_server`/`s_client` interop covers both groups in both engine roles on OpenSSL, AWS-LC, and BoringSSL. Native supports both parameter sets, and its standalone evidence is in-memory only. The full `just ci` gate, including integration footprint checks and Memcheck, passes. No TLS-Anvil or tlsfuzzer run exercises these groups. Approved-only capability rows carry both groups: `crypto.supportsParameterSet` answers about the primitive rather than the RFC 10024 composition, and FIPS 203 approves ML-KEM, so the standalone groups belong there while the hybrids stay out. Empty `kem_groups` defaults keep the client's existing ClientHello bytes unchanged (wire goldens); a default server now recognizes the standalone codepoints and refuses an ML-KEM-only offer with `KeyExchangePolicyRejected`. |
| Server group policy | Proven | `ServerConfig.classical_groups` sets the classical groups a server accepts and their preference order; null keeps the build default, an empty slice refuses classical key exchange, and HelloRetryRequest follows the same list. Standalone KEM, hybrid, then classical is the cross-family preference order. A ClientHello whose implemented groups are all excluded fails with `KeyExchangePolicyRejected` and `handshake_failure`, with `out` untouched and the engine left in `wait_ch` (#257). In-memory record-adapter tests cover the default, an empty classical list, hybrid exclusion, explicit P-384 with and without a keypair, per-ClientHello validation, HRR and ClientHello2 completion, refusal, and two-share ordering. All three lists empty is rejected with `NoKeyExchangeGroups`. No interop or tlsfuzzer run exercises an explicit `classical_groups` list; the upstream hybrid matrix sets an explicit one-group `hybrid_groups` list on each run. Capability rows remain a build claim, so a group can be listed for a provider that cannot answer it (#260). |
| ML-DSA authentication (#245) | Partial | Chain signatures, CertificateVerify, and signing: ML-DSA-44/65/87 AlgorithmIdentifiers parse, map to `mldsa44/65/87`, verify through `crypto.mldsa` on native, OpenSSL, AWS-LC, and BoringSSL, and `PrivateKey` signs from a seed-only PKCS#8. `signature_algorithms` and `signature_algorithms_cert` advertise the sets the backend supports. Evidence in both directions: a client completes a handshake against an OpenSSL-issued ML-DSA-65 root over an ECDSA leaf; a client completes a handshake and HTTP exchange against `openssl s_server` holding an ML-DSA-65 leaf key; a server with an ML-DSA-65 credential completes an in-memory handshake and is driven by `openssl s_client`; required client auth is proven in both directions, in memory and against `openssl s_server -Verify` / `s_client -cert` with ML-DSA credentials; a tlsfuzzer conversation offers only ML-DSA-65 and tlslite verifies the CertificateVerify signature with `dilithium-py`; and Wycheproof ML-DSA verify vectors run against `crypto.mldsa.verify`. Flipped signature bytes return `CertificateSignatureInvalid` for chains and `SignatureVerificationFailed` for CertificateVerify. Not proven: TLS-Anvil cannot exercise ML-DSA (v1.5.3 excludes the scheme constants from its implemented lists, so its client never offers them), and no FIPS-validated provider with ML-DSA is available here, so an approved-only run is algorithm policy, not a validated-module claim (`docs/research/PQC_FIPS_PROVIDER.md`) |
| KeyUpdate | Proven | Both directions and both roles, with a flood bound |
| HelloRetryRequest | Proven | Both roles in memory and in TLS-Anvil; forced-HRR OpenSSL interop in both directions runs in CI |
| External PSK | Proven | In-memory client/server handshakes with no server certificate, application data in both directions, certificate fallback, exact `psk_dhe_ke` encoding, and binder-tamper rejection |
| Session resumption | Partial | The engine, `tls.ticket` stateless AES-256-GCM sealer/opener/`KeyRing`, and `tls_nonblocking` client and server flows are proven in byte-stream tests covering issuance, resumption without server certificates, ticket age encoding, unknown-key and expiry fallbacks, key rotation, pipelined application data, unanswered ticket discard, and small `record_size_limit` skipping (#244). `SessionTicket.encode`/`decode`/`decodeView` pack the active fields into a compact versioned encoding (161 bytes for a typical 92-byte identity, 1,094 worst case) and `ClientHandshake.PskStart.resumption_view` resumes from the borrowed view without materializing the 1,096-byte struct; unit and in-memory resumption tests cover round-trips, malformed inputs, and resuming a server-issued ticket from compact bytes (#272). Persistence, key-rotation scheduling, and replay policy remain yours. |
| 0-RTT early data | Partial | Offer, accept, and reject are proven; native and auto tlsfuzzer conversations gate bounded decline skipping, skip-budget exhaustion, missing EndOfEarlyData, and ALPN/exact-suite mismatch; accept is gated on the RFC 8446 §4.2.10 exact-suite, ALPN, and first-identity checks; ticket-age and anti-replay policy are yours, and the engine default is off |
| Caller-driven readiness server | Proven | `tls_nonblocking.Server` has byte-stream and OpenSSL tests on Linux. It validates credential DER once at `Credentials.init`, selects pre-validated credentials by SNI, and extracts `EstablishedSession` at `handshake_complete`; tests destroy retired DER and private-key storage before application data and a KeyUpdate round-trip while a replacement generation handshakes. The footprint gate reports the compact connection separately from pooled `HandshakeScratch`, including full-sized, 8 KiB ring, transient-TX, and detached-idle layouts. Byte-stream tests transfer 64 KiB through 8 KiB permanent and transient TX buffers, detach and reattach idle storage, and exercise caller-owned overflow slots for 16 KiB application records and large ClientHellos, including pool exhaustion and reuse. `http` runs `just conformance-run-tls-readiness` in `just ci`, and `h2spec` over TLS passes on ubuntu-26.04 and macos-26 (HTTP CI run `49653060815` at `ae4efee`, pinned to `tls` v0.6.1). |
| Caller-driven readiness client | Proven | `tls_nonblocking.Client` has in-memory handshake, ALPN, partial-write, and close_notify tests against `tls_nonblocking.Server`. `SocketClient` retains its loopback coverage. OpenSSL `s_server` tests run in the integration gate. Seven-byte reads and three-byte writes fragment the handshake and application data. The exchange verifies the generated certificate and hostname, negotiates `h2`, and transfers data in both directions. It also transfers data before and after a KeyUpdate. The request arrives while inbound plaintext remains partially consumed. OpenSSL's trace must contain the client's `update_not_requested` response. A disjoint ALPN test requires the exact OpenSSL `no_application_protocol` peer alert. Both directions send authenticated `close_notify`. `ClientHandshake.extractEstablished()` produces the compact `EstablishedClientSession` (224 B OpenSSL, 1,152 native, against `ClientHandshake`'s 1,768 / 3,360); unit tests pin that its connected events, KeyUpdate responses, rollback, flood caps, and post-handshake `NewSessionTicket`/`deriveSessionTicket` match the handshake engine, including SHA-384 and SNI/ALPN tickets. Integration tests also poison and reuse the released client scratch for a concurrent handshake while the first session stays live, pin an address-literal host ticket that omits SNI, and cover `Client.deinit()` mid-handshake, after failure, after establish, and repeatedly; `tls_std` tests reuse one client `Scratch` across two open connections with retained peer chains. `tls_nonblocking.Client.init()` takes a worker `HandshakeScratch` and releases it at `handshake_complete` (`Client` 5,080 to 368 B OpenSSL, 6,640 to 1,296 native); `SocketClient.init()` keeps that scratch on its stack, shrinking a finished socket from 104,176 to 33,936 B (105,744 to 34,864 native); `tls_std.Client.connect()` takes a worker `Scratch` and shrinks from 153,416 to 66,800 B OpenSSL (154,976 to 67,744 native), with the `Writer` buffering inside the single record output buffer and encrypting in place instead of carrying a duplicate 16 KiB TX staging buffer (#273). `zig build footprint` reports the `Client`, `EstablishedClientSession`, scratch, and `SocketClient` storage (aarch64-linux). HTTP's consumer evidence remains bound to `tls` v0.6.1, not this commit. |
| kTLS | Proven | Linux only; key export and the kernel data plane |
| C ABI | Partial | Client lifecycle: init, start, handle_record, complete_write, send_application_data, send_alert, deinit, plus the flattened event and the alert mapping; see `include/baskingspot_tls.h`. `conformance/src/anvil_client_c.c` drives a full handshake, application-data echo, KeyUpdate, and close_notify through the published `libbaskingspot_tls.a`, and the `anvil-client-c` job in `.github/workflows/tls-anvil-client.yml` is wired to grade it with the same strict TLS-Anvil client parent report as the Zig harness on OpenSSL, AWS-LC, and BoringSSL. That lane has not run in CI yet: the job was added after the 2026-12-10 client
run, so no TLS-Anvil capture of the C ABI exists; the C ABI's evidence is the
in-memory C ABI tests. `just conformance/ci` compiles the harness through the conformance build, so a broken symbol surface fails the PR gate even though the lane has not run. The Zig harness imports the engine directly, so a layout or `callconv(.c)` mistake is invisible to it (#256). Server shims, record-buffer access, and certificate verification are still absent from C. |
| TLS 1.2, DTLS, Windows | Out of scope | Not coming |

The default build selects `native` and links no libcrypto. `-Dcrypto=auto`
retains header detection. OpenSSL, AWS-LC, and BoringSSL are each CI-gated and
each passed the same conformance suite. The default path completes native/native
and native/OpenSSL handshakes through the evidence in the table. Its facade
caller owns all primitive buffers. The C ABI stays libcrypto-only and rejects
`-Dcapi -Dcrypto=native`.

Native verifies RSA PKCS#1 v1.5 and RSA-PSS certificate-chain signatures,
RSA-PSS CertificateVerify with SHA-256/384/512, Ed25519, and ML-DSA. It signs
Ed25519, RSA-PSS, and ML-DSA CertificateVerify and loads unencrypted P-256/P-384
PKCS#8 and SEC1 keys, RSA private keys, Ed25519 seeds, and ML-DSA seeds from PEM
or DER. ML-DSA accepts only a seed-only PKCS#8. Encrypted PEM remains
unsupported on every backend (#114).
RSASSA-PSS SubjectPublicKeyInfo issuer keys return
`CertificateSignatureAlgorithmUnsupported` because `rsa_pss_pss_*` is
unsupported (#219).

The engine itself, meaning parsing, framing, transcript, and record sequencing,
allocates nothing. `rules/no-tls-owned-allocations.yml` scans every engine file
under `src/` outside `src/test/` and `src/bench/`, and it carries no per-file
exception: the harnesses that do allocate are test-only and live in `src/test/`
and `src/bench/`.
The libcrypto backends allocate during setup and inside their
own routines, and that is stated rather than hidden.

ECDSA P-256/SHA-256, P-384/SHA-384, and (where the compiled fastp engine backs
P-521) P-521/SHA-512 CertificateVerify and certificate-chain signatures route
through the backend sign seam: `p256_nistz`/`fastp` on native and
`EVP_DigestVerify` on OpenSSL, AWS-LC, and BoringSSL, loading an uncompressed
SEC1 key handle per verification. Other ECDSA hash pairings and compressed
P-256/P-384 points stay on `std.crypto.sign.ecdsa`, RSA-PSS and RSA PKCS#1
v1.5 verify through the module in `certificate_parser.zig`, and Ed25519 through
`std.crypto.sign.Ed25519`. ML-DSA (#245) calls `crypto.mldsa`, which runs in the
linked provider on OpenSSL, AWS-LC, and BoringSSL and in the crypto package's
in-tree implementation on native. RSA-PSS signing also goes through the backend
seam: provider-backed on libcrypto and in-tree `crypto.rsa` on native. #183's
"verification is in tree" statement holds for RSA and Ed25519 and the other
ECDSA hash pairings; the three TLS ECDSA schemes verify in the selected
backend.
ECDSA P-256/P-384 signing uses `crypto.ecdsa`, with RFC 6979 nonces on every
backend (#82, #183). P-521/SHA-512 signing uses `crypto.p521` and the same
fastp engine through the backend sign seam, and is advertised only where
`backend.supportsCurve(.p521)` and `backend.supportsScheme(.ecdsa_p521_sha512)`
are true (compiled fastp; #237). Ed25519 signing and verification use
`std.crypto.sign.Ed25519` on every backend; libcrypto only loads the key and
exports its raw seed for the in-tree signer. CertificateVerify accepts ECDSA
P-256/P-384 (and P-521 where supported), RSA-PSS, Ed25519, and ML-DSA in
non-approved profiles (#237, #245). Approved-only negotiation excludes Ed25519
CertificateVerify because these operations run outside the linked FIPS module.

P-521/SHA-512 has no Zig 0.17 `std.crypto` curve implementation, so P-521 keys
are supported as uncompressed SEC1 points only; compressed P-521 points are
unsupported. Where the compiled fastp engine is absent, the capability tables
omit `ecdsa_secp521r1_sha512`, a P-521 key fails at load (`UnsupportedCurve`
on native, `UnsupportedKeyScheme` on libcrypto where the key loads), and
`Parsed.verify` returns `CertificateSignatureNamedCurveUnsupported`. The
in-memory P-521/SHA-512 chain, CertificateVerify, and server-handshake tests
run on every lane with fastp compiled; no OpenSSL interop or
TLS-Anvil/tlsfuzzer run exercises P-521 yet (#237).

The libcrypto backend covers AEAD, SHA-2, key exchange, ML-KEM, RSA-PSS
signing, and ML-DSA (#183, #245). Native covers the same primitives in tree,
including both ML-KEM parameter sets, RSA-PSS signing, and ML-DSA.

## How a claim gets proven

A claim is proven when a command in this repository fails if the claim becomes
false. Four gates carry most of the weight.

**`just ci`** runs the unit tests, the handshake replays against OpenSSL, the
libcrypto and native backend lanes, the approved-only profiles, lint, the
examples, the C ABI example, the bench adapter tests, the consumer-gate
selftest, the integration suites, Linux Memcheck, auto-detected libcrypto
conformance, and native conformance. It is the gate a change must pass before it
lands. CI also runs `just check` for the OpenSSL Safe and Fast suites,
`just check-backend-boringssl`, `just distribution-ci`, and the macOS
integration lane.

**TLS-Anvil** runs the full test catalogue against a wrapper around the engine,
as both client and server, on all three libcrypto backends. The most recent
scheduled all-backend runs completed 437 cases per role on each backend with
zero unexpected results: client run `48673013618` at `a641fbd` (92 passed, 6
expected failed, 134 expected skipped, 205 not attempted per backend) and server
run `48405495156` at `a87e192` (105 passed, 175 expected skipped, 157 not
attempted per backend). Both commits are later than the qualified candidate.
The expected failures are the DSA-root cases in #52, and the not-attempted rows
are endpoint-mode cases the harness did not exercise. The #91 series captures,
with per-case results and provenance, are committed under
`docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/`. The native role runs are narrower
(strength 1, the RFC 8446 package for one endpoint) and also carry zero
unexpected results: 65 of 65 client tests and 73 of 73 server tests finished.
In the client run the only failing cases, six in each of the two partial classes, were DSA-root certificate combinations, while
every RSA-root and ECDH_ECDSA-root combination in those same rows strictly
succeeded. That is the attribution #52 predicted, checked case by case rather
than inferred from the alert text.

**tlsfuzzer** drives the server over a real socket with an independently
maintained TLS test suite. The conformance suite also connects the built client
to OpenSSL `s_server` and the built server to OpenSSL `s_client`. Client-side
behavior against a hostile server is covered by the unit and replay tests.

**The consumer gate** replaces the dependency pins in two downstream consumers
and runs their suites against one fixed tls commit. It proves the package works
outside this repository, which no amount of in-tree testing does. The procedure
is `docs/research/CONSUMER_GATE.md`.

Security claims rest on `docs/research/THREAT_MODEL.md` for the attacker model
and `docs/research/NEGATIVE_SPACE.md` for what the engine does with each class
of malformed input.

## Performance

The committed TLS performance captures use libcrypto. A separate capture
compares native against libcrypto for AES-256-GCM seal/open over a keyed
context with no record framing: at revision `94957db` on `launchpad`
(Neoverse-V3), native is 5.07-5.55x slower at 4 KiB and 16 KiB
(`docs/research/perf/20261127-095500-launchpad-aead-backends/`). It predates
the current crypto revision and has not been retaken.

Three host-native n=10 TLS captures, on an Intel `c7i.2xlarge`
(`sapphirerapids`), a Graviton3 `c7g.2xlarge` (`neoverse_v1`), and an Apple M1
Max (`apple_m1`). On every comparable application-data row, tls is faster than
OpenSSL libssl. Against rustls it wins every AES-GCM row on x86_64 and macOS
and 26 of 30 AES-GCM rows on `c7g.2xlarge` (trailing by 0.7–5.6% on 16B and
128B server-to-client rows), and wins large ChaCha20 records on all three
platforms. The small-record ChaCha20 result is platform-dependent: rustls leads
on the x86_64 16B and 128B rows, through 1350B on aarch64, and on macOS 128B;
tls leads macOS 16B and 1350B upward.

The canonical aarch64 `c7g.2xlarge` capture at
`docs/research/perf/20261202-215006-ec2-c7g-2xlarge/` (`cpu: neoverse_v1`,
revision `52bd282`) supersedes the earlier `apple_m1`-pinned capture from
before #229 (#233). A second host-native aarch64 capture on `launchpad`
(`neoverse_v3`) is committed at
`docs/research/perf/20261127-060603-launchpad-neoverse-v3/`.

The row-by-row accounting, including which rows are not comparable across
implementations and why, is in `docs/research/PERFORMANCE.md`. The raw captures
and the disassembly are next to it under `docs/research/perf/`. A 15% regression
gate compares a fresh n=10 capture against the committed baseline; it runs by
hand on EC2, not in CI.

The handshake row is deliberately excluded from cross-implementation claims.
tls verifies the server's CertificateVerify signature, rustls's harness uses a
verifier that does not, and libssl's behavior without a trust store is opaque.
The row is reported on its own.

## What is not proven

- **No FIPS 140-3 claim, and the approved-only build cannot support one.**
  `-Dcrypto-approved-only=true` narrows negotiation to approved algorithms; it
  is an algorithm policy, not a validation. These operations run outside the
  linked module in every build: ECDSA and Ed25519 signing and signature
  verification for certificate chains and CertificateVerify (#183, #237), the
  TLS key schedule (`crypto.hmac`, `hkdf.zig`), stateless ticket sealing in
  `ticket.zig` (`std.crypto` AES-256-GCM, #244), and ephemeral key generation
  and ECDSA nonce entropy from the crypto package's `entropy.zig` (Linux
  `getrandom` or libc `arc4random_buf`). Hello randoms are supplied by the
  caller. On the libcrypto backends, the transcript hash (`SHA*_Init` bypasses
  the provider) and EC key construction (`EC_POINT_mul`, `EC_KEY_*`) also run
  outside the provider; RSA-PSS signing uses the provider RNG for its salt.
  ML-DSA verification and signing run inside the provider on the libcrypto
  backends (#245) and in the crypto package's in-tree implementation on native.
  A consumer that must use only validated cryptography should use a stack whose
  whole policy is inside the module. What the flag does buy is negotiation
  that an approved-mode peer accepts: AES-GCM suites, P-256/P-384 groups, no
  X25519, and both standalone ML-KEM groups; the RFC 10024 hybrid groups stay
  excluded because the composition is this library's own construction, not
  because FIPS 203 excludes ML-KEM.

- **No external audit.** The security work here is an internal adversarial pass,
  not a third-party audit. Say so if you are evaluating it for a decision.
- **The qualified candidate predates the October 2026 audit.** PlanetScale's
  audit run `tls-95c3d57` led to issues #153–#163. Each fix landed with a
  regression test after candidate `8814f1e`, but no gate run has re-qualified a
  commit that contains them. The candidate's qualification is evidence for that
  commit only.
- **Caller obligations.** Ticket storage, expiry, rotation, replay rejection,
  SNI partitioning, 0-RTT anti-replay, trust anchors, and the drive loop belong
  to you. The engine documents the seam; it does not enforce your policy.
- **The hardware matrix.** AMD, Graviton4, and Intel Macs are not measured. The
  claims cover the three n=10 TLS captures and the `launchpad` Neoverse-V3
  captures (TLS application data and native AEAD).
- **The C ABI.** Client lifecycle only. Only the client direction has a grading
  harness (the TLS-Anvil client parent report), and its dedicated CI job has not
  run yet (added after the 2026-12-10 client run). Server shims, record-buffer access, and certificate verification do
  not exist in C yet.
- **HTTP readiness client's dependency revision.** The caller-driven server
  clears its consumer gate: HTTP runs `just conformance-run-tls-readiness` in
  `just ci`, and `h2spec` over TLS passes on ubuntu-26.04 and macos-26 (HTTP CI
  run `49653060815` at `ae4efee`). The HTTP client transport still has loopback
  evidence only at the consumer layer. The OpenSSL peer evidence above belongs
  to this repository's `SocketClient` tests. Both HTTP results remain bound to
  `tls` v0.6.1, HTTP's pinned revision, not this commit.
- **Deployment shapes beyond the tested profiles.** The resource and recovery
  checks cover the recorded Linux profiles, not every kernel, allocator, or
  connection pattern a deployment will see.

## Changing this page

A claim moves when its evidence moves, in the same commit. If you land work that
changes the status of a row, change the row. If you land evidence that a row is
wrong, fix it before you do anything else.

A stale readiness page is worse than no page: it is a claim nobody checked.
