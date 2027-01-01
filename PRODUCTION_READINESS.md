# Production readiness

This page answers one question: what does tls actually do, and what proves it?

It is not a release note and not a roadmap. Tags through v0.13.0 exist, but the
API is not frozen. The claims below bind to the commits that produced their
evidence; a later commit inherits nothing automatically.

## The claim

`tls` is in production use as a Sans-I/O TLS 1.3 engine. The current release
is v0.13.0 at `e150bb99f20b46e1bba15f11c44d8d8b870f734b`. It passed CI run
`52273833930` (x86_64, aarch64 native, BoringSSL, integrations, and
distribution; macOS runs in the advisory workflow) and the consumer gate
against handoff `5e76ffb` and z53 `b42969b`
(`docs/research/CONSUMER_GATE/20261228-launchpad-e150bb9/`). It adds self-signed
leaf identity in both roles and ships `include/baskingspot_tls.h` in the release
archive. It pins stdx v0.11.0 and crypto v0.1.1. The gap-closure code is qualified at `404ec40`:
CI run `51862683236`, native TLS-Anvil client run `51863209990`, native
TLS-Anvil server run `51863212595` with the `p521` credential, and fuzz run
`51863216017` including the native differential X.509 oracle binary; v0.12.0
adds the dependency pins and release metadata on top of that code. The
September 2026 `8814f1e` record additionally ran a bounded private handoff
resource/recovery profile; that profile was not repeated, and its limits
remain in the limits below. The v0.11.0, v0.11.1, and gap-closure consumer
records remain at `docs/research/CONSUMER_GATE/20261225-launchpad-de4fb15/`,
`docs/research/CONSUMER_GATE/20261225-launchpad-f8c0e05/`, and
`docs/research/CONSUMER_GATE/20261225-launchpad-404ec40/`. No committed
consumer record exists for v0.7.0 through v0.10.0. Features added after
`8814f1e` and verified for `404ec40` include the October 2026 audit fixes
(#153-#163), ML-DSA (#245), standalone ML-KEM groups (#258), P-521/SHA-512
(#237), the v0.10.0 state and record rewrite (#269-#275), the December 2026
audit fixes, and the gap-closure changes in `404ec40`.

Qualification is per commit and per profile. It does not travel to a later
commit because the branch moved.

**The default `native` backend is production-supported.** The
`baskingspot/crypto` package records two independent reviews of its native
primitives at refs `3527720` and `0c7fc5a` and calls native its production
target. The `tls` integration was independently reviewed in December 2026 at
`39b8473` (five Opus 5.6 surfaces and two Mythos 5.2 passes, all FIX-FIRST); the
findings are fixed in `73a412d`, `76e0f81`, `b59ed08`, `d4b59b0`, `68f926d`,
and `d460811`, with a verification pass at `d4cd2f8` closing the two medium
regressions and low residue. Native runs in the x86_64 and aarch64 Linux CI
lanes, the TLS-Anvil client and server workflows, tlsfuzzer, and the native
fuzz job; current run records are in the evidence log. The committed
native-vs-libcrypto AEAD capture at `346a8cd` (`launchpad` Neoverse-V3, n=10,
500ms, load average 1.02) shows native at 0.70-0.77x the OpenSSL 3.5.9 time in
`docs/research/perf/20261225-214140-launchpad-aead-backends/`; the older
`94957db` capture predates crypto v0.1.0 and is historical. Native keeps the
documented constraints:
vendored `fastp`/`fastpq` stack, lazy-init, speculative-store-bypass, and work
pool obligations below. Production builds may select `native`, `openssl`,
`aws-lc`, or `boringssl`.

Native compiles the vendored `fastp` and `fastpq` C and assembly from
`baskingspot/crypto` v0.1.1 on supported targets (`fastp` also compiles into
libcrypto builds for P-521 signing). Native ML-DSA signing can reach about
170 KiB of stack and `fastp` up to 56 KiB; reserve 192 KiB per thread that may
run fastpq signing, or keep ML-DSA off small-stack fibers. Both engines
initialise lazily and curve initialisation is a spin wait that is not fork-safe.
On Granite Rapids, Emerald Rapids, and client cores with the same prefetcher,
callers must disable speculative store bypass process-wide; this library does
not provide that call. `fastp` keeps a process-global pool of eight work slots
and falls back to `std.heap.page_allocator` for a work area of about 70 KiB when
all slots are busy, so not every native primitive buffer is caller-owned. The
crypto package's Valgrind constant-time suite in v0.1.1 covers fastp P-384/P-521
generic NEON signing on aarch64 and portable C plus forced MULX/AVX2 assembly
fields on x86_64 (IFMA/AVX-512 variants are outside it); fastpq remains outside
that suite. That package's
readiness page lists the limits. Choosing a libcrypto backend does
not move ECDSA P-256/P-384 or Ed25519 signing, RSA or Ed25519 verification, or
P-521 signing (fastp) out of tree.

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
| Client and server RFC 8449 `record_size_limit` | Partial | ClientHello/EncryptedExtensions boundary tests, inbound/outbound and KeyUpdate enforcement in both roles, 64/512-byte flight fragmentation and retry, resumption-epoch early data, fragmented client second flight with client auth (`record_size_limit: fragmented client second flight completes with client auth`), and client post-handshake reassembly when a caller buffer is bound (`ClientHandshake.Config.reassembly`, `EstablishedClientSession.bindPostHandshakeStorage`, `tls_nonblocking.Buffers.reassembly`, `tls_std.Config.post_handshake_reassembly_storage`). A caller that binds no buffer still rejects a fragmented `NewSessionTicket` or `KeyUpdate` with `error.UnexpectedEof`; the wrappers default to no buffer. The OpenSSL 3.5.x interop test asserts the negotiated state rather than claiming OpenSSL honors the offer (OpenSSL does not answer the extension); no third-party RFC 8449 peer interop is gated. |
| Certificate chains, hostname verification, leaf policy | Proven | Chain and policy tests, name-constraint fixtures, and TLS-Anvil. `certificate.IdentityPolicy.leaf_fingerprint` authenticates self-signed leaves in both roles without a CA bundle. Mutual, same-key/distinct-leaf, missing-certificate, bad-CertificateVerify, and default-CA tests run in `src/test/certificate_identity.zig`; wrapper tests prove the digest survives extraction. External-PSK and resumption tests require null fingerprints because those flows send no Certificate. |
| Per-ALPN client authentication | Proven | Core handshakes select required client authentication after ClientHello for `service-mux-01` and no client authentication for `postgresql-quic-02`. Tests cover CertificateRequest presence and absence, the `certificate_required` alert mapping, valid leaf retention, and setter rejection after the server flight. PSK regressions refuse late non-none authentication after PSK selection and preserve late `.none`. Refusal leaves policy and early-data state unchanged. Manual admission tests cover both orders. Run `52682011814` passed these contracts on x86_64 and aarch64 (#281). |
| Verified peer leaf DER access | Proven | `peerLeafDer()` on both cores and record adapters returns caller-retained DER only after connection. Tests cover both roles, failed chains, failed CertificateVerify, empty client Certificate, and PSK or unretained nulls (#281). |
| TLS exporters and RFC 9266 channel binding | Proven | RFC 8448 supplies the SHA-256 exporter secret. OpenSSL TLS13-KDF supplies independent SHA-256 and SHA-384 vectors. Core, adapter, and extracted-session tests require identical output. OpenSSL `s_client -keymatexport` matches on every advertised suite. Lifecycle, bounds, and zeroization tests guard the secret. RFC 8446 §7.5 hashes caller contexts of any length. Independent SHA-256 and SHA-384 vectors and the Zig regression cover a 256-byte context. Run `52682011814` passed these contracts on x86_64 and aarch64 (#281). |
| Workload URI SAN and caller leaf policy | Proven | `singleUriSan` rejects zero and duplicate URI SANs. URI validation rejects empty or dot segments, percent encoding, wildcards, and ambiguous authorities. Prefix tests enforce path-segment boundaries. Parser and full-handshake tests reject unauthorized leaves with `bad_certificate` before Finished (#281). |
| AES-128-GCM, AES-256-GCM, ChaCha20-Poly1305 | Proven | Record tests and OpenSSL interop for each |
| Default `native` crypto backend | Proven | ECDH, ECDSA, ML-KEM-768, RSA PKCS#1 v1.5 and RSA-PSS chain verification, and RSA-PSS CertificateVerify match libcrypto. Native client/server examples exchange application data in memory and over TCP. The in-memory server loads its P-256 key from a PKCS#8 PEM file. Native loads unencrypted P-256/P-384 (and P-521 where the compiled fastp engine backs it) PKCS#8 and SEC1 keys from PEM and DER, RSA private keys from PEM and DER, and Ed25519 seeds from PKCS#8. Native tests cover verified chains, hostname rejection, untrusted anchors, RSA-signed ECDSA chains, RSA-PSS-signed RSA chains, RSA-PSS CertificateVerify signing and verification with SHA-256/384/512, Ed25519 CertificateVerify in memory and against OpenSSL in both directions, P-384 ECDH, P-384 CertificateVerify, P-521/SHA-512 chain and CertificateVerify, all three RFC 10024 hybrid groups, and both standalone ML-KEM groups. Captured Google, Cloudflare, and example.com chains verify through their RSA issuer roots. All 777 RSA PKCS#1 v1.5 and 428 RSA-PSS Wycheproof cases match the expected results. Captured signatures match libcrypto on acceptance and tamper rejection. Native ECDH and ECDSA reject malformed P-256 and P-384 points. A foreign ServerHello with those points receives an exact `illegal_parameter` alert. Encrypted PEM remains unsupported on every backend. Local end-to-end tests complete a handshake over a `ServerHello` whose `legacy_version` reads 0x0301 while `supported_versions` selects 0x0304, and feed an unknown extension inside a post-handshake `NewSessionTicket` while application data keeps flowing. Native TLS-Anvil client and server runs are workflow-gated with the native backend; the latest workflow runs and the earlier local `7bb2ed1` attribution are recorded in the evidence log. Native compiles vendored fastp/fastpq C and assembly; see the native crypto constraints above. |
| X25519 and P-256 key exchange | Proven | Handshake tests and OpenSSL interop |
| P-384 key exchange | Proven, opt-in | Bidirectional OpenSSL interop on every non-FIPS libcrypto backend. Native conformance covers client-side P-384 key exchange against OpenSSL. |
| RFC 10024 hybrid groups | Proven, default on | `ClientHandshake` shares `x25519_mlkem768` and `ServerConfig` answers both ML-KEM-768 hybrids (the P-384 hybrid is opt-in because it requires a P-384 keypair); an in-memory default-policy handshake reaches application data over the hybrid group. The upstream tlsfuzzer matrix covers all three groups on OpenSSL, AWS-LC, BoringSSL, and native; the libcrypto lanes also run OpenSSL `s_server`/`s_client` interop. Native's ML-KEM-768 differential compares against OpenSSL, and its every-advertised-PQ-group handshake matrix covers all three hybrids and both standalone ML-KEM groups. Both roles report `negotiatedGroup()` once connected, and the server's group survives `extractEstablished()` as `EstablishedSession.negotiatedGroup()`; the C ABI does not expose it. A server also reports the groups a ClientHello advertised through `peerOfferedGroup()`, including after a `KeyExchangePolicyRejected` refusal rolled the handshake back (#261). A resumed handshake reports the group it used. A client with `classical_fallback = .reject` fails a classical ServerHello with `ClassicalKeyExchangeRejected` and `handshake_failure` before key derivation. An approved-only build ships no hybrid group, so both defaults resolve to classical there. One in-memory test (#260) completes an authenticated handshake over every PQ group the build's capability row lists, with both roles restricted to that group, so a lane whose linked provider cannot answer a listed group fails; the capability queries themselves remain build policy, not a provider probe. |
| Standalone ML-KEM groups (#258) | Partial, opt-in | `mlkem768` (`0x0201`) and `mlkem1024` (`0x0202`) use the draft-ietf-tls-mlkem §4 raw KEM secret, exact `pk`/`ct` share lengths, and `illegal_parameter` for a wrong-length server ciphertext. In-memory client/server handshakes cover both groups where supported, pure-KEM preference ahead of hybrids, and ML-KEM-1024 HelloRetryRequest. OpenSSL `s_server`/`s_client` interop covers both groups in both engine roles on OpenSSL, AWS-LC, and BoringSSL. Native supports both parameter sets, and its standalone evidence is in-memory only. The full `just ci` gate, including integration footprint checks and Memcheck, passes. No TLS-Anvil or tlsfuzzer run exercises these groups. Approved-only capability rows carry both groups: `crypto.supportsParameterSet` answers about the primitive rather than the RFC 10024 composition, and FIPS 203 approves ML-KEM, so the standalone groups belong there while the hybrids stay out. Empty `kem_groups` defaults keep the client's existing ClientHello bytes unchanged (wire goldens); a default server now recognizes the standalone codepoints and refuses an ML-KEM-only offer with `KeyExchangePolicyRejected`. |
| Server group policy | Proven | `ServerConfig.classical_groups` sets the classical groups a server accepts and their preference order; null keeps the build default, an empty slice refuses classical key exchange, and HelloRetryRequest follows the same list. Standalone KEM, hybrid, then classical is the cross-family preference order. A ClientHello whose implemented groups are all excluded fails with `KeyExchangePolicyRejected` and `handshake_failure`, with `out` untouched and the engine left in `wait_ch` (#257). In-memory record-adapter tests cover the default, an empty classical list, hybrid exclusion, explicit P-384 with and without a keypair, per-ClientHello validation, HRR and ClientHello2 completion, refusal, and two-share ordering. All three lists empty is rejected with `NoKeyExchangeGroups`. No interop or tlsfuzzer run exercises an explicit `classical_groups` list; the upstream hybrid matrix sets an explicit one-group `hybrid_groups` list on each run. Capability rows remain a build claim, so a group can be listed for a provider that cannot answer it (#260). |
| ML-DSA authentication (#245) | Partial | Chain signatures, CertificateVerify, and signing: ML-DSA-44/65/87 AlgorithmIdentifiers parse, map to `mldsa44/65/87`, verify through `crypto.mldsa` (provider on OpenSSL, AWS-LC, and BoringSSL; fastpq or in-tree on native), and `PrivateKey` signs from a seed-only PKCS#8. `signature_algorithms` and `signature_algorithms_cert` advertise the sets the backend supports. Evidence in both directions: an in-memory client handshake over a chain whose ML-DSA-65 root signs an ECDSA leaf verifies the chain and CertificateVerify (the handshake test uses `insecure_no_chain_anchor`; a trust-store anchor test separately loads an ML-DSA-65 root and anchors a chain); a client completes a handshake and HTTP exchange against `openssl s_server` holding an ML-DSA-65 leaf key; a server with an ML-DSA-65 credential completes an in-memory handshake and is driven by `openssl s_client`; required client auth is proven in both directions, in memory and against `openssl s_server -Verify` / `s_client -cert` with ML-DSA credentials; a tlsfuzzer conversation offers only ML-DSA-65 and tlslite verifies the CertificateVerify signature with `dilithium-py`; and Wycheproof ML-DSA verify vectors run against `crypto.mldsa.verify`. Flipped signature bytes return `CertificateSignatureInvalid` for chains and `SignatureVerificationFailed` for CertificateVerify. Not proven: TLS-Anvil cannot exercise ML-DSA (v1.5.3 excludes the scheme constants from its implemented lists, so its client never offers them), and no FIPS-validated provider with ML-DSA is available here, so an approved-only run is algorithm policy, not a validated-module claim (`docs/research/PQC_FIPS_PROVIDER.md`) |
| KeyUpdate | Proven | Both directions and both roles, with a flood bound |
| HelloRetryRequest | Proven | Both roles in memory and in TLS-Anvil; forced-HRR OpenSSL interop in both directions runs in CI |
| External PSK | Proven | In-memory client/server handshakes with no server certificate, application data in both directions, certificate fallback, exact `psk_dhe_ke` encoding, and binder-tamper rejection |
| Session resumption | Partial | The engine, `tls.ticket` stateless AES-256-GCM sealer/opener/`KeyRing`, and `tls_nonblocking` client and server flows are proven in byte-stream tests covering issuance, resumption without server certificates, ticket age encoding, unknown-key and expiry fallbacks, key rotation, pipelined application data, unanswered ticket discard, and small `record_size_limit` skipping (#244). `SessionTicket.encode`/`decode`/`decodeView` pack the active fields into a compact versioned encoding (161 bytes for a typical 92-byte identity, 1,094 worst case) and `ClientHandshake.PskStart.resumption_view` resumes from the borrowed view without materializing the 1,096-byte struct; unit and in-memory resumption tests cover round-trips, malformed inputs, and resuming a server-issued ticket from compact bytes (#272). Persistence, key-rotation scheduling, and replay policy remain yours. |
| 0-RTT early data | Partial | Offer, accept, and reject are proven; native and auto tlsfuzzer conversations gate bounded decline skipping, skip-budget exhaustion, missing EndOfEarlyData, and ALPN/exact-suite mismatch; accept is gated on the RFC 8446 §4.2.10 exact-suite, ALPN, and first-identity checks; ticket-age and anti-replay policy are yours, and the engine default is off |
| Caller-driven readiness server | Proven | `tls_nonblocking.Server` has byte-stream and OpenSSL tests on Linux. It validates credential DER once at `Credentials.init`, selects pre-validated credentials by SNI, and extracts `EstablishedSession` at `handshake_complete`; tests destroy retired DER and private-key storage before application data and a KeyUpdate round-trip while a replacement generation handshakes. The footprint gate reports the compact connection separately from pooled `HandshakeScratch`, including full-sized, 8 KiB ring, transient-TX, and detached-idle layouts. Byte-stream tests transfer 64 KiB through 8 KiB permanent and transient TX buffers, detach and reattach idle storage, and exercise caller-owned overflow slots for 16 KiB application records and large ClientHellos, including pool exhaustion and reuse. Overflow slots are acquired only once the small ring is full, so a 5-byte pre-auth header holds nothing; a peer that fills the ring can still hold a slot until the record completes or the connection is torn down, and callers must enforce a per-connection read/handshake deadline. `write()` queues `KeyUpdate(update_not_requested)` and returns `WouldBlock` without accepting plaintext when the TX key is at the AEAD usage-limit threshold; `next()` also queues it before application output. HTTP's `main` branch pins `tls` v0.9.0; the committed HTTP CI record is still run `49653060815` at `ae4efee` (bound to `tls` v0.6.1), and no committed HTTP run covers the v0.9.0 pin. |
| Caller-driven readiness client | Proven | `tls_nonblocking.Client` has in-memory handshake, ALPN, partial-write, and close_notify tests against `tls_nonblocking.Server`. `SocketClient` retains its loopback coverage. A loopback test shows `SocketClient.Options.credentials` answering a server that requires a client certificate. OpenSSL `s_server` tests run in the integration gate. Seven-byte reads and three-byte writes fragment the handshake and application data. The exchange verifies the generated certificate and hostname, negotiates `h2`, and transfers data in both directions. It also transfers data before and after a KeyUpdate. The request arrives while inbound plaintext remains partially consumed. OpenSSL's trace must contain the client's `update_not_requested` response. A disjoint ALPN test requires the exact OpenSSL `no_application_protocol` peer alert. Both directions send authenticated `close_notify`. `ClientHandshake.extractEstablished()` produces the compact `EstablishedClientSession` (304 B OpenSSL, 1,296 native aarch64, against `ClientHandshake`'s 1,840 / 3,520); unit tests pin that its connected events, KeyUpdate responses, rollback, flood caps, and post-handshake `NewSessionTicket`/`deriveSessionTicket` match the handshake engine, including SHA-384 and SNI/ALPN tickets and full reference-identity binding for address literals. Integration tests also poison and reuse the released client scratch for a concurrent handshake while the first session stays live, pin an address-literal host ticket that omits SNI, and cover `Client.deinit()` mid-handshake, after failure, after establish, and repeatedly; `tls_std` tests reuse one client `Scratch` across two open connections with retained peer chains. `Client.Options.key_log` exports NSS key-log lines and wipes retained secrets on establish, failure (after flushing derived lines), or teardown. `tls_nonblocking.Client.init()` takes a worker `HandshakeScratch` and releases it at `handshake_complete` (`Client` to 496 B OpenSSL / 1,488 B native aarch64); `SocketClient.init()` keeps that scratch on its stack, leaving a finished socket at 34,064 B OpenSSL / 35,056 B native aarch64; `tls_std.Client.connect()` takes a worker `Scratch` and finishes at 66,912 B OpenSSL / 67,920 B native aarch64, with the `Writer` buffering inside the single record output buffer and encrypting in place instead of carrying a duplicate 16 KiB TX staging buffer (#273). `tls_std` and `tls_nonblocking` send `KeyUpdate(update_not_requested)` automatically one record before the TX AEAD usage limit; a client-facing peer `KeyUpdate` response is answered under the TX lease instead of poisoning a racing writer, and fatal `tls_std` read errors latch and send the mapped alert. `zig build footprint` reports the `Client`, `EstablishedClientSession`, scratch, and `SocketClient` storage (aarch64-linux). HTTP's `main` branch pins `tls` v0.9.0; its consumer evidence remains run `49653060815` at `ae4efee`, bound to `tls` v0.6.1, not this commit. |
| kTLS | Proven | Linux only; key export and the kernel data plane |
| C ABI | Partial | Client lifecycle: init, start, handle_record, complete_write, send_application_data, send_alert, deinit, plus the flattened event and the alert mapping; see `include/baskingspot_tls.h`. `conformance/src/anvil_client_c.c` drives a full handshake, application-data echo, KeyUpdate, and close_notify through the published `libbaskingspot_tls.a`, and the `anvil-client-c` job in `.github/workflows/tls-anvil-client.yml` grades it with the same strict TLS-Anvil client parent report as the Zig harness on OpenSSL, AWS-LC, and BoringSSL. The lane passed on all three backends in run `50067049579` at `47882c7` and run `51603330841` at `3757be8`; in the latter the three C summaries report 437/437 finished, 92 passed, 6 expected failed, and 0 unexpected skips. No raw C ABI capture is committed and no run covers the fixed HEAD. `just conformance/ci` compiles the harness through the conformance build, so a broken symbol surface fails the PR gate. The Zig harness imports the engine directly, so a layout or `callconv(.c)` mistake is invisible to it (#256). `baskingspot_tls_client_init_insecure` does not authenticate the server; only the insecure initializer exists in the published C header, and `handle_record` returns `BASKINGSPOT_TLS_ERR_BUFFER_TOO_SHORT` after in-place processing when `out` is smaller than a full record, which is not retryable. Server shims, record-buffer access, and certificate verification are still absent from C. |
| TLS 1.2, DTLS, Windows | Out of scope | Not coming |

The default build selects `native` and links no libcrypto. `-Dcrypto=auto`
retains header detection. OpenSSL, AWS-LC, and BoringSSL are each CI-gated and
each passed the same conformance suite. The default path completes native/native
and native/OpenSSL handshakes through the evidence in the table. TLS buffers
remain caller-owned, but the crypto package's native fastp engine keeps a
process-global work pool and falls back to `page_allocator` when all eight slots
are busy, so not every native primitive buffer is caller-owned; the libcrypto
backends allocate during setup and inside their own routines. The C ABI stays
libcrypto-only and rejects `-Dcapi -Dcrypto=native`.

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
own routines, and the crypto package's native fastp work pool and
`page_allocator` fallback are stated above rather than hidden.

ECDSA P-256/SHA-256, P-384/SHA-384, and (where the compiled fastp engine backs
P-521) P-521/SHA-512 CertificateVerify and certificate-chain signatures route
through the backend sign seam: `p256_nistz`/`fastp` on native and
`EVP_DigestVerify` on OpenSSL, AWS-LC, and BoringSSL, loading an uncompressed
SEC1 key handle per verification. Other ECDSA hash pairings and compressed
P-256/P-384 points stay on `std.crypto.sign.ecdsa` with the same strict DER
check. RSA-PSS and RSA PKCS#1 v1.5 verify through the in-tree module in
`certificate_parser.zig` on every backend, and Ed25519 verifies through
`std.crypto.sign.Ed25519`. ML-DSA (#245) calls `crypto.mldsa`, which runs in the
linked provider on OpenSSL, AWS-LC, and BoringSSL and in the crypto package's
fastpq or in-tree implementation on native. RSA-PSS signing also goes through
the backend seam: provider-backed on libcrypto and in-tree `crypto.rsa` on
native. #183's "verification is in tree" statement holds for RSA and Ed25519
and the non-TLS ECDSA hash pairings; the three TLS ECDSA schemes verify in the
selected backend.
ECDSA P-256/P-384 signing uses `crypto.ecdsa` with RFC 6979 nonces on every
backend (#82, #183): on libcrypto builds the scalar is copied out of the
provider key and signed in-tree over `std.crypto` arithmetic, and on native
P-256 uses `std.crypto`/`p256_nistz` while P-384 uses the vendored fastp
engine. P-521/SHA-512 signing uses `crypto.p521` and the same fastp engine on
every backend, and is advertised only where `backend.supportsCurve(.p521)` and
`backend.supportsScheme(.ecdsa_p521_sha512)` are true (compiled fastp; #237).
Ed25519 signing and verification use `std.crypto.sign.Ed25519` on every backend;
libcrypto only loads the key and exports its raw seed for the in-tree signer.
CertificateVerify accepts ECDSA P-256/P-384 (and P-521 where supported),
RSA-PSS, Ed25519, and ML-DSA in non-approved profiles (#237, #245).
Approved-only negotiation excludes Ed25519 CertificateVerify because these
operations run outside the linked FIPS module.

P-521/SHA-512 has no Zig 0.17 `std.crypto` curve implementation, so P-521 keys
are supported as uncompressed SEC1 points only; compressed P-521 points are
unsupported and certificate signatures use SHA-512 (an ecdsa-with-SHA256/384
OID over a P-521 key is rejected). Where the compiled fastp engine is absent,
the capability tables omit `ecdsa_secp521r1_sha512`, a P-521 key fails at load
(`UnsupportedCurve` on native, `UnsupportedKeyScheme` on libcrypto where the
key loads), and `Parsed.verify` returns `CertificateSignatureNamedCurveUnsupported`.
The in-memory P-521/SHA-512 chain, CertificateVerify, and server-handshake tests
run on every lane with fastp compiled; the chain and server-handshake tests use
the insecure no-chain-anchor mode. Conformance covers P-521 in both OpenSSL
interop directions and in a tlsfuzzer P-521 server handshake on the native and
auto-detected libcrypto lanes. The native TLS-Anvil server workflow accepts a
`p521` credential and passed with it in run `51847379849` at `d8e1266` (437/437
finished, 105 passed, 175 expected skipped, 0 unexpected skipped), repeated at
`404ec40` in run `51863212595` with the same counts and `0` failed. The client TLS-Anvil suite now derives P-521 leaf
chains whenever the client offers `ECDSA_SHA512` (patched
`CertificateDerivation.filterEcdsaPublicKeyGroups`; see
`conformance/scripts/anvil-chain-provider-patch/NOTICE.md`). Client run
`51863209990` at `404ec40` finished 437/437 with 92 passed, 6 expected_failed
(DSA-root certificate combinations, now including P-521 leaves), 134
expected_skipped, and 0 unexpected; every RSA-root and ECDSA-root P-521 case
succeeded. The crypto package's Memcheck suite runs fastp P-384/P-521 deterministic
signing on aarch64 generic NEON and on x86_64 portable C plus forced MULX/AVX2
fields; IFMA/AVX-512 assembly variants are outside it. Under Linux arm64 Memcheck this repo's
`scripts/check-memory.sh` still passes `--skip=P-521` for the tls-level P-521
handshake tests, while the x86_64 lane runs them.

The libcrypto backend covers AEAD, SHA-2, key exchange, ML-KEM, RSA-PSS
signing, ML-DSA, and ECDSA verification for the three TLS schemes (#183, #245).
It does not own ECDSA P-256/P-384 or Ed25519 signing, RSA or Ed25519
verification, P-521 signing (fastp), the TLS key schedule, or ticket sealing.
Native covers the same primitives in tree (with fastp/fastpq on supported
targets), including both ML-KEM parameter sets, RSA-PSS signing, and ML-DSA.

## How a claim gets proven

A claim is proven when a command in this repository fails if the claim becomes
false. Five gates carry most of the weight.

**`just ci`** runs the unit tests, the handshake replays against OpenSSL, the
libcrypto and native backend lanes, the approved-only profiles, lint, the
examples, the C ABI example, the bench adapter tests, the consumer-gate
selftest, the integration suites, Linux Memcheck, auto-detected libcrypto
conformance, and native conformance. It is the gate a change must pass before it
lands. CI also runs `just check` for the OpenSSL Safe and Fast suites,
`just check-backend-boringssl`, `just distribution-ci`, and the macOS
integration lane.

**TLS-Anvil** runs the full test catalogue against a wrapper around the engine,
as both client and server, on all three libcrypto backends. The latest
scheduled all-backend runs are client `51603330841` at `3757be8` and server
`51348926437` at `f6e8307`, both green; both predate the crypto v0.1.0 pin
(`39b8473`) and the December 2026 fixes, and no TLS-Anvil run covers the fixed
HEAD. The last fully recorded all-backend runs completed 437 cases per role on
each backend with zero unexpected results: client `48673013618` at `a641fbd`
(92 passed, 6 expected failed, 134 expected skipped, 205 not attempted per
backend) and server `48405495156` at `a87e192` (105 passed, 175 expected skipped,
157 not attempted per backend). The expected failures are the DSA-root cases in
#52, and the not-attempted rows are endpoint-mode cases the harness did not
exercise. The [#91 archive](https://github.com/baskingspot/tls/tree/cc60accc41b8fc134b64a598854bdd5c92d1321c/docs/research/TLS_ANVIL_91_CHAIN_FIXTURE)
contains the per-case results and provenance. The `anvil-client-c`
job exercises the published C ABI on all three backends and passed in run
`50067049579` at `47882c7` and run `51603330841` at `3757be8` (three C summaries:
437/437 finished, 92 passed, 6 expected failed, 0 unexpected skips).

Native TLS-Anvil runs are now part of both workflow matrices alongside the
libcrypto backends. Native client run `51811798600` at `ccdabfd` finished
437/437 reports with 92 passed, 6 expected failed, 134 expected skipped, and
0 unexpected skipped; the expected failures are the DSA-root cases from #52.
Native server run `51811802247` at `ccdabfd` finished 437/437 with 105 passed,
0 failed, 175 expected skipped, 157 not attempted, and 0 unexpected skipped.
Earlier local runs at `7bb2ed1` (2026-12-02, Linux arm64) had the same
DSA-root attribution.

**tlsfuzzer** drives the server over a real socket with an independently
maintained TLS test suite. The conformance suite also connects the built client
to OpenSSL `s_server` and the built server to OpenSSL `s_client`. Client-side
behavior against a hostile server is covered by the unit and replay tests. CI
run `51811778852` at `ccdabfd` is green and covers tlsfuzzer on the native and
libcrypto lanes.

**Fuzzing** runs through `just fuzz` (OpenSSL, every target),
`just fuzz-native` (native-reachable targets), and `just fuzz-native-oracle`
(the differential X.509 chain target against a libcrypto oracle in a separate
test binary); all run under safe mode from `.github/workflows/fuzz.yml`. The
scheduled gate was red for three consecutive weeks (runs `47655253577`,
`49150861513`, and `50611469262` all failed in `fuzz: stateful handshake model`
with `expected 4, found 0`). The engine resets both post-handshake budgets on
non-empty server application data; the oracle reset only the KeyUpdate budget.
`68f926d` resets the ticket budget, adds the 12-20 reproducer to the corpus,
splits the corpus restore/save steps with `if: always()`, and adds the native
job. The native fuzz root includes the stateful handshake and name-constraints/
SAN targets; the differential X.509 chain target runs in the separate
`-Dnative-oracle` binary so the main native library and test binary stay
libcrypto-free. Fuzz run `51811806187` at `ccdabfd` passed the libcrypto and
native jobs at 10,000 iterations; `just fuzz-native-oracle 100` passed locally
with the oracle target.

The scheduled run `52099541057` at `cb02376` passed both jobs. A local run of
the same target on that commit then failed with `expected .connected, found
.closed`: the oracle closed a connection on `close_notify`, but the engine does
not latch closure. The caller owns that rule, and the `tls_std`,
`tls_nonblocking`, and `tls_ktls` integrations apply it. The oracle no longer
has a closed state, the corpus holds the case, and 641,378 runs of the stateful
target alone found no other failure.

**The consumer gate** replaces the dependency pins in two downstream consumers
and runs their suites against one fixed tls commit. It proves the package works
outside this repository, which no amount of in-tree testing does. The procedure
is `docs/research/CONSUMER_GATE.md`.

Security claims rest on `docs/research/THREAT_MODEL.md` for the attacker model
and `docs/research/NEGATIVE_SPACE.md` for what the engine does with each class
of malformed input.

## Performance

The committed TLS performance captures use libcrypto. The current
native-vs-libcrypto AEAD capture compares AES-256-GCM seal/open over a keyed
context at revision `346a8cd` on `launchpad` (Neoverse-V3, OpenSSL 3.5.9) in
`docs/research/perf/20261225-214140-launchpad-aead-backends/` (n=10, 500ms,
load average 1.02): native measured 0.70-0.77x the OpenSSL time across the
4 KiB and 16 KiB seal/open rows. The older capture at revision `94957db`
(`docs/research/perf/20261127-095500-launchpad-aead-backends/`) predates
crypto v0.1.0 and is historical.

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
implementations and why, is in `docs/research/PERFORMANCE.md`. The
[benchmark archive](https://github.com/baskingspot/tls/tree/cc60accc41b8fc134b64a598854bdd5c92d1321c/docs/research/perf)
contains the raw captures and disassembly. A 15% regression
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
  linked module in every build: ECDSA and Ed25519 signing; RSA (PSS and
  PKCS#1 v1.5) and Ed25519 signature verification; ECDSA verification only for
  non-TLS hash pairings and compressed P-256/P-384 points (the three TLS ECDSA
  verification schemes call `EVP_DigestVerify` on libcrypto builds); the TLS
  key schedule (`crypto.hmac`, `hkdf.zig`); stateless ticket sealing in
  `ticket.zig` (`std.crypto` AES-256-GCM, #244); and classical ephemeral key generation
  and ECDSA nonce entropy from the crypto package's `entropy.zig` (Linux
  `getrandom` or libc `arc4random_buf`). Hello randoms are supplied by the
  caller. On the libcrypto backends, the transcript hash (`SHA*_Init` bypasses
  the provider) and EC key construction (`EC_POINT_mul`, `EC_KEY_*`) also run
  outside the provider. RSA-PSS signing uses the provider RNG for its salt.
  Provider ML-KEM operations can also draw from that RNG. `warmCrypto()`
  requests one byte from it on libcrypto builds and does nothing on native.
  ML-DSA verification and signing run inside the provider on the libcrypto
  backends (#245) and in the crypto package's fastpq or in-tree implementation
  on native. P-521 signing uses the vendored fastp engine on every backend, and
  fastp/fastpq C and assembly are compiled into both native and libcrypto
  builds on supported targets.
  A consumer that must use only validated cryptography should use a stack whose
  whole policy is inside the module. What the flag does buy is negotiation
  that an approved-mode peer accepts: AES-GCM suites, P-256/P-384 groups, no
  X25519, and both standalone ML-KEM groups; the RFC 10024 hybrid groups stay
  excluded because the composition is this library's own construction, not
  because FIPS 203 excludes ML-KEM.

- **No external audit.** The security work here is an internal adversarial pass,
  not a third-party audit. The December 2026 independent review of `39b8473`
  was model-assisted (Opus 5.6 on five surfaces and Mythos 5.2 on two targeted
  passes); every report was FIX-FIRST and the findings are fixed in commits
  `73a412d`, `76e0f81`, `b59ed08`, `d4b59b0`, `68f926d`, and `d460811`, with
  the documentation update following. A verification pass at `d4cd2f8` found
  two medium regressions and five low items; `d460811` fixes the regressions
  and all but the documented anchor-lookup performance residual. No
  independent pass ran after `d460811`, and that review is not a qualification
  or a third-party audit.
- **The qualified candidate predates the October 2026 audit and the post-candidate
  features.** PlanetScale's audit run `tls-95c3d57` led to issues #153–#163. Each
  fix landed with a regression test after candidate `8814f1e`, but no gate run
  has re-qualified a commit that contains them or the later ML-DSA (#245),
  standalone ML-KEM (#258), P-521 (#237), v0.10.0 state/record rewrite
  (#269-#275), or December 2026 audit fixes. The candidate's qualification is
  evidence for that commit only. A consumer-gate record for v0.11.0 is at
  `docs/research/CONSUMER_GATE/20261225-launchpad-de4fb15/`; it did not repeat
  the conformance, resource, or recovery gates.
- **Caller obligations.** Ticket storage, expiry, rotation, replay rejection,
  SNI partitioning, 0-RTT anti-replay, trust anchors, and the drive loop belong
  to you. The engine documents the seam; it does not enforce your policy. Native
  adds the fastp/fastpq stack floor (reserve 192 KiB per signing thread; fastp up
  to 56 KiB), the non-fork-safe lazy curve initialization spin wait, the
  process-wide speculative store bypass disablement requirement on affected
  Intel cores, and the fastp work pool/page_allocator fallback described above.
- **Record usage limit.** The AES-GCM TX limit is `2^24` records per key and
  applies only to TX application data: at the limit `sendApplicationData` and
  `sendPreparedApplicationData` return `error.KeyUpdateRequired`, while
  `KeyUpdate` and alert records remain sendable. RX enforces only the `u64`
  sequence wrap. `tls_std` and `tls_nonblocking` send
  `KeyUpdate(update_not_requested)` automatically one record before the limit;
  direct `handshake_core`/`RecordLayer` callers query `keyUpdateDue()`/
  `txKeyUpdateDue()` and call `sendKeyUpdate()` themselves. This is tighter than
  RFC 8446 §5.5's `2^24.5` AES-GCM bound.
- **Client post-handshake reassembly.** The client reassembles a fragmented
  `NewSessionTicket` or `KeyUpdate` from caller-owned storage: the handshake
  buffer on `ClientHandshake` and its extracted `EstablishedClientSession`,
  `bindPostHandshakeStorage`, `tls_nonblocking.Buffers.reassembly`, or
  `tls_std.Config.post_handshake_reassembly_storage`. A caller that binds no
  buffer still gets `error.UnexpectedEof` for a fragmented post-handshake
  message; the wrappers default to no buffer.
- **Trust-store loaders.** `tls_nonblocking.anchors.loadSystem`/`addSystemCerts`
  take explicit `SystemOptions` (`cert_file`, `cert_dir`) and never read the
  environment, so a setuid caller must apply its own secure getenv; `cert_dir`
  is one directory and colon-separated `SSL_CERT_DIR` lists are unsupported.
  `tls_std.trust_store.loadSystem` ignores `SSL_CERT_FILE`/`SSL_CERT_DIR` and
  reads the macOS keychain on macOS and fixed Linux paths. Both share the PEM
  decoder: malformed DER fails the load, well-formed unsupported certificates
  (unrecognized OID, unsupported version or critical extension) are skipped and
  counted, expired anchors are skipped, FIFOs/devices/directories are skipped
  without blocking, duplicate-subject roots both stay and anchor, and an
  anchor's `notBefore`/`notAfter` is checked against verification time.
- **The remaining native coverage limits.** Native has a Linux aarch64 CI lane
  and native TLS-Anvil client and server workflows; its fuzz root includes the
  stateful handshake and name-constraints/SAN targets, and the differential
  X.509 chain target runs in the separate `-Dnative-oracle` binary. P-521 has
  OpenSSL interop in both roles, a tlsfuzzer server handshake, native TLS-Anvil
  server coverage with the `p521` credential, and client TLS-Anvil coverage
  through the patched certificate derivation. The crypto package's Memcheck
  suite in v0.1.1 runs fastp P-384/P-521 signing on aarch64 generic NEON and on
  x86_64 portable C plus forced MULX/AVX2 fields; IFMA/AVX-512 assembly
  variants are outside it. This tls commit pins crypto v0.1.1, so those crypto
  changes are inherited. P-521 tests run under x86_64 Memcheck and
  are skipped under Linux arm64 Memcheck (`--skip=P-521`) because Valgrind
  cannot translate fastp's NEON engine at the tls layer.
- **The hardware matrix.** AMD, Graviton4, and Intel Macs are not measured. The
  claims cover the three n=10 TLS captures and the `launchpad` Neoverse-V3
  captures (TLS application data and historical native AEAD).
- **The C ABI.** Client lifecycle only. `anvil-client-c` has passed on all three
  libcrypto backends (`50067049579` at `47882c7`, `51603330841` at `3757be8`),
  but no run covers the fixed HEAD and no raw capture is committed. Server
  shims, record-buffer access, and certificate verification do not exist in C
  yet. Only `baskingspot_tls_client_init_insecure` is published, and it does not
  authenticate the server.
- **HTTP readiness client's dependency revision.** The caller-driven server
  clears its consumer gate: HTTP runs `just conformance-run-tls-readiness` in
  `just ci`, and `h2spec` over TLS passes on ubuntu-26.04 and macos-26 (HTTP CI
  run `49653060815` at `ae4efee`). HTTP's `main` branch pins `tls` v0.9.0, but
  the committed HTTP results remain bound to `tls` v0.6.1; no committed HTTP
  run covers the v0.9.0 pin. The HTTP client transport still has loopback
  evidence only at the consumer layer; the OpenSSL peer evidence above belongs
  to this repository's `SocketClient` tests.
- **Deployment shapes beyond the tested profiles.** The resource and recovery
  checks cover the recorded Linux profiles, not every kernel, allocator, or
  connection pattern a deployment will see.

## Changing this page

A claim moves when its evidence moves, in the same commit. If you land work that
changes the status of a row, change the row. If you land evidence that a row is
wrong, fix it before you do anything else.

A stale readiness page is worse than no page: it is a claim nobody checked.
