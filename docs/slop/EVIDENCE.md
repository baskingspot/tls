# tls readiness evidence log

Evidence behind `PRODUCTION_READINESS.md`. This is the audit trail: revisions,
run IDs, per-claim tables, and forensic notes. The human-facing status page is
`PRODUCTION_READINESS.md`; this file is where you check whether a claim on that
page is true.

For historical raw logs, profiles, and checksums cited below, resolve the
original `docs/research/` paths in the [complete archive](https://github.com/baskingspot/tls/tree/cc60accc41b8fc134b64a598854bdd5c92d1321c/docs/research).

## 2026-12-30 SocketClient client credentials

Scope: `tls_nonblocking.SocketClient.Options.credentials`, forwarded to
`ClientHandshake.Config.credentials`. Base revision `c634fe8`; host macOS
aarch64, Zig 0.17.1.

- **Focused test.** `SocketClient: credentials answer a required client
  certificate request` runs a loopback `tls_nonblocking.Server` with
  `client_auth = .required` and `.leaf_fingerprint`, and requires the server's
  `clientCertificateFingerprint()` to equal the SHA-256 of
  `client_ecdsa_cert_der`. `just ci` in `integrations/tls-nonblocking` passed
  90 of 90 tests.
- **Linux aarch64, Zig 0.17.1.** The revised test uses `.leaf_fingerprint`
  on both peers and checks both leaf digests without a test trust override.
  `zig build test footprint -j2` passed 90 integration tests and 5 unit tests.
  `SocketClient` measured 35,056 bytes.
- **Mutation check on Linux.** On both the submitted and revised tests,
  removal of `.credentials = options.credentials` failed only the new test.
  The server reported `error.ClientCertificateRequired` through `context.failure`
  before the fingerprint assertions. Both versions passed after restoration.
- **Footprint.** `SocketClient including its buffers` stays 35,056 B native
  aarch64; `Options` is not stored.
- **Root gate.** `just ci` passed every step before `examples-ci`, which fails
  on macOS at `example-epoll_pingpong`: the example is Linux-only, and
  `examples-ci` calls it on every platform. `capi-ci`, `integrations-ci`, and `just conformance/ci` then exited 0.
  `check-memory` runs only on Linux and did not run.

## 2026-12-30 dual-ALPN readiness review

Scope: CI, protocol, and documentation corrections on the dual-ALPN
integration branch. No local build ran under the resource hold.

- **Initial failure.** CI run `52675567130` failed the x86_64 native core at
  `src/test/handshake_server_scenarios.zig:6902`. It also failed both
  `tls-nonblocking` handshake ceilings at `src/tests.zig:325` and `:362`.
  The OpenSSL core passed 1,294 tests with five skips before the native
  failure. The aarch64 native lane passed.
- **Layout evidence.** The integrations footprint in run `52678795624`
  measured native x86_64 `EstablishedSession` at 1,472 bytes,
  `EstablishedClientSession` at 1,536, and `ClientHandshake` at 3,904.
  The `tls-std` limits are 107,712 bytes for Server plus Scratch and 140,288
  for Client plus Scratch. Those combined values remain ceilings. The
  architecture-specific assertions passed again in run `52682011814`.
- **PSK and client authentication.** RFC 8446 §4.3.2 prohibits
  CertificateRequest after PSK selection. Tests cover both late configuration
  phases and all three policies. Refusal leaves policy, verification, phase,
  PSK selection, and early-data state unchanged. Manual admission tests cover
  client authentication before and after PSK selection. Run `52682011814`
  passed these tests in the OpenSSL, AWS-LC, BoringSSL, native, and
  approved-only lanes on x86_64 and aarch64.
- **Exporter context.** RFC 8446 §7.5 hashes `context_value` before
  HKDF-Expand-Label. The §7.1 HkdfLabel bound applies to that hash, not the
  caller's context. An independent `python3 -B` HMAC/HKDF calculation
  reproduced both existing empty-context vectors. The 256-byte `c` context
  produced `bfa41ebf4a054d15ced919277e46c3f6f7aff502fc1c6a47b754e55dce4729a9`
  for SHA-256 and
  `f4a361e1787e8d5cb3f99116d22c94e0c4fbae4fd9b09a32dc93173dcd23378d`
  for SHA-384. The Zig known-answer test passed in run `52682011814`.
- **Approved-only ALPN.** Run `52678795624` failed both core ALPN tests
  because their ClientHello offered only X25519. The helper now offers P-256
  and selects its ServerHello share through `serverShareForTest`. Run
  `52682011814` passed both approved-only lanes with 1,221 passes and 82
  skips each.
- **Gate status.** Run `52682011814` passed every protocol test and
  integration job. Its only failure was the changelog structure check:
  `exportKeyingMaterial` belonged in its existing Added entry. Commit
  `fe91de2` made that correction. Run `52686261741` was pending when this
  note was written.

## 2026-12-28 dual-ALPN integration primitives (#281)

Scope: per-ALPN client authentication on `handshake_core.Server`, verified
peer leaf DER access, RFC 8446 §7.5 / RFC 9266 exporters, and zero-allocation
workload URI SAN policy in both roles. Base revision `319e629`; host launchpad
Linux aarch64, Zig 0.17.1, native and OpenSSL 3.5.9 backends. The work stays on
the `dual-alpn` integration branch pending review. No consumer repository
changed.

- **Negative test first.** The new ALPN tests did not compile against the base
  because the client-auth setters returned `void` and had no late-call error.
  The base setters also asserted outside `wait_client_hello`.
- **Focused suites.** `zig build test-bin` followed by
  `./zig-out/bin/test --filter='core ALPN'` passed two tests. The filter
  `./zig-out/bin/test --filter='core ALPN,core: client authentication completes both ways,CertificateRequest offer'`
  passed five tests. The cases cover required and absent client authentication,
  a valid client certificate, an omitted certificate, the exact
  `certificate_required` alert mapping, and late setter rejection.
- **Mutation check.** Adding `wait_client_flight` to the accepted configuration
  phases failed the service-mux test with
  `expected error.UnexpectedMessage, found void`. Restoring the guard and
  rebuilding returned the focused tests to green.
- **Peer leaf access.** The initial tests did not compile because `peerLeafDer`
  and the core client retention binding did not exist. The focused filter
  `./zig-out/bin/test --filter='peerLeafDer,core ALPN,optional client auth accepts empty,required client auth verifies real,external PSK decline'`
  passed eight tests. Removing the connected-state guard exposed DER after a
  bad CertificateVerify and failed the intended null assertion. Restoring the
  guard returned all eight tests to green. A size probe reported
  `core_client=1616 client_handshake=3456`, unchanged from the base layout.
- **Exporter vectors and lifecycle.** The lifecycle tests did not compile
  because the exporter API and application state did not exist. RFC 8448
  supplies `exp master` `fe22f881176eda18eb8f44529e6792c50c9a3f89452f68d8ae311b4309d3cf50`.
  OpenSSL 3.5.9 TLS13-KDF and an independent Python HKDF calculation produced
  RFC 9266 outputs `e3b0946bf2f4668144f22872e0afd51dc9608638c6f9b2584b98c6cd3a4affad`
  for SHA-256 and `86c7384762d0c3202388e20495152b35f0b448bd56c88a654c7290662541b7ba`
  for SHA-384. Thirteen focused native tests passed. Fifteen focused OpenSSL
  tests passed, including `s_client -keymatexport` on every advertised suite.
  `-ign_eof` keeps that peer open long enough to read the HTTP response.
- **Exporter mutations.** Changing the outer label failed the fixed-vector
  comparison. Removing both connection guards returned exporter bytes before
  connection and failed `expected error.NotConnected, found void`. Dropping the
  compact-session exporter copy failed the full-versus-compact comparison.
  Restoring each implementation returned the focused tests to green.
- **Exporter layout.** Native measures Suite 560, ServerHandshake 3,696,
  ClientHandshake 3,520, EstablishedSession 1,216, and
  EstablishedClientSession 1,296. OpenSSL measures Suite 520,
  ServerHandshake 2,144, ClientHandshake 1,840, EstablishedSession 224, and
  EstablishedClientSession 304. The peer-leaf pointer adds 8 bytes to the
  libcrypto client layouts. Nonblocking measures Client 496 / 1,488 and
  SocketClient 34,064 / 35,056 on OpenSSL / native. The std wrapper measures
  Client 66,912 / 67,920. No full gate ran under the task's focused-test limit.
- **Workload URI SAN and leaf policy.** The helper and callback tests did not
  compile against the base. Five focused tests now cover zero and duplicate URI
  SANs, canonical URI forms, every required rejection, exact and partial path
  prefixes, both parser roles, and a full mTLS rejection with `bad_certificate`
  before Finished. Prefix-boundary, duplicate-SAN, and callback-removal
  mutations each failed on the intended assertion. The callback pointer adds
  16 bytes to handshake layouts and worker scratch, not compact sessions.
- **Environment limit.** The AWS-LC lane does not compile in this devshell:
  its headers identify as BoringSSL and the backend mismatch stops the build.
  The host was not changed. AWS-LC and BoringSSL remain size-test ceilings,
  while prose uses measured OpenSSL and native values.

## 2026-12-28 self-signed leaf identity (#280)

Scope: `certificate.IdentityPolicy.leaf_fingerprint` in both roles, the
authenticated DER-leaf SHA-256 accessors, wrapper propagation, and PSK negative
space. Base revision `78b956e`; host launchpad Linux aarch64, Zig 0.17.1,
OpenSSL 3.5.9. The tests use the existing OpenSSL-produced ECDSA fixtures,
including `server_ecdsa_cert_der` and `server_ecdsa_ip_cert_der` over one key.
No new crypto package API or fixture generator was needed.

- **Focused suites.** `zig build test -Dcrypto=openssl` passed 1,275 tests with
  9 skipped. `zig build test -Dcrypto=native` passed 1,161 tests with 8 skipped,
  plus the native core and socket-interop roots. The ten tests in
  `src/test/certificate_identity.zig` cover mutual self-signed authentication
  with no insecure override, distinct fingerprints for two certificates over
  one key, absent required certificates, invalid CertificateVerify in both
  roles, unchanged CA defaults, external PSK, and resumption. The PSK tests
  require null fingerprints in both roles. `tls_std` and `tls_nonblocking`
  tests prove that the fingerprints survive compact-session extraction.
- **Mutation checks.** Hashing an empty slice failed the mutual and
  same-key/distinct-leaf tests. Forcing CA mode separately in the client and
  server parse paths failed the mutual test with `MissingTrustAnchor` in the
  corresponding role. Removing the required-client-certificate check failed
  with `expected error.ClientCertificateRequired, found void`. Ignoring
  CertificateVerify errors failed both invalid-signature tests. Replacing the
  connected fingerprints with a non-null zero digest failed the external-PSK
  and resumption tests with `expected null`. Changing the public config
  defaults to fingerprint mode failed both default-CA tests. Restoring the
  implementation returned all ten focused tests to green.
- **Review.** An independent Opus 5.6 security review of the policy, core
  state transitions, and tests found no findings. It confirmed that identity
  is exposed only in `connected`, PSK cannot inherit it, CA defaults stay
  unchanged, and the application authorizes the fingerprint.
- **Full gate.** `just ci` exited 0 in 26m12s. This included the OpenSSL,
  AWS-LC, BoringSSL, native, approved-only, integration, distribution,
  Memcheck, and conformance gates. `zig build footprint` reports native
  `Client` 1,440 B and `SocketClient` 35,008 B; OpenSSL reports 448 B and
  34,016 B. `tls_std` measures native `Client` 67,872 B and OpenSSL `Client`
  66,864 B after retaining the fingerprint across extraction.
- **Release qualification.** Release-prep commit `e150bb9` passed CI run
  `52273833930`. `just qualify-candidate` passed against handoff `5e76ffb` and
  z53 `b42969b`; the record is
  `docs/research/CONSUMER_GATE/20261228-launchpad-e150bb9/`. Release workflow
  `52281040283` tagged v0.13.0 at `e150bb9`. The site URL returned the tag
  archive, and `include/baskingspot_tls.h` is present in that archive.

## 2026-12-27 stateful fuzz oracle: scheduled failures and close_notify

- **Scheduled failures.** Crash inputs from runs `47655253577`,
  `49150861513`, and `50611469262` all reproduce `expected 4, found 0` at
  `68db931` and all pass at `cb02376`. Removing the `ticket_burst` reset that
  `68f926d` added makes all three fail again. Oracle error, not an engine error.
- **Second oracle error.** `just fuzz 10000` at `cb02376` on aarch64-linux
  failed with `expected .connected, found .closed`: the server sent
  `close_notify`, then application data, and the client engine delivered it.
  RFC 8446 §6.1 data-after-closure handling is caller-owned (R006-006b). The
  oracle dropped its `.closed` phase. The `after_close_ops` corpus entry fails
  against the old oracle and passes against the new one. The public docs and the
  C header now state the caller rule.
- **Depth.** The stateful target alone (temporary test filter) ran 641,378
  iterations in 25 minutes with no failure.

## 2026-12-26 dependency bump and v0.12.0 release

- **stdx v0.11.0.** Tag `v0.11.0` at `ff82e83`; `update-deps.py --dep stdx
  --ref v0.11.0` aligned all 15 consumers (including `shed` `72992c9` with its
  dirty `justfile` left untouched). `crypto` and `shed` and `ziglint` needed
  `zon2nix` regeneration (`7097c72`, `0cad7b1`, `4c0c61d`). `grpc` also pinned
  `http` to `99ecd94` because http v0.8.2 still carried stdx v0.10.0.
- **crypto v0.1.1.** Release tag `v0.1.1` at `bbe6b1c`; release workflow
  `51994495033`/CI `51990681820` green. CI/site metadata uses Linux-only
  `ci.yml` with advisory `macos.yml` after gh-actions v0.17.0.
- **tls v0.12.0.** Pin `stdx` v0.11.0 (`f54d7cb`) and `crypto` v0.1.1
  (`cb9a84e`), then release-prep `f0bbe47`; CI run `51994895300` green,
  consumer gate green against handoff `c37657b` and z53 `ae6310c`, record
  `docs/research/CONSUMER_GATE/20261226-launchpad-f0bbe47/`; release workflow
  tagged `v0.12.0` at `f0bbe47`.
- **quic.** `85ae8f4` pins tls v0.12.0 and `dbfc6ce` pins crypto v0.1.1 on
  top of stdx v0.11.0 (`89ef649`). kiba was notified to update its pins.

## 2026-12-25 gap closure (candidate 404ec40, Opus 5.6 reviewed)

Scope: the remaining tls/native readiness gaps after v0.11.1 — client
post-handshake reassembly, native differential X.509 chain fuzzing, P-521
client TLS-Anvil and crypto fastp constant-time coverage, arm64 Memcheck
disposition, a current native AEAD capture, and the current qualification.
Code candidate `404ec40a1ce86ee46b0277edfd28f8725c016ae5`; host launchpad
Linux aarch64, Zig 0.17.1, OpenSSL 3.5.9.

- **Client post-handshake reassembly.** `ClientHandshake` and
  `EstablishedClientSession` reassemble fragmented `KeyUpdate` and
  `NewSessionTicket` messages from caller storage. Extraction clears the
  session buffer; callers bind storage with `bindPostHandshakeStorage`
  (`tls_nonblocking.Buffers.reassembly` and
  `tls_std.Config.post_handshake_reassembly_storage` expose the option).
  Regression tests cover split messages, a returned ticket followed by a
  trailing fragment, corrupted-event protection, wrapper `tls_std` and
  `tls_nonblocking` paths, and the no-buffer error. Opus 5.6 review found the
  ticket/trailing-fragment aliasing and the extraction-buffer lifetime issues;
  both are fixed in `404ec40`.
- **Native differential X.509 fuzz oracle.** `test-native-oracle` builds with
  `-Dnative-oracle` against libcrypto; the main native library and test binary
  stay libcrypto-free. `just fuzz-native-oracle` runs it; fuzz run `51863216017`
  at `404ec40` passed both fuzz jobs at 10,000 iterations.
- **P-521 client TLS-Anvil.** The `CertificateDerivation` filter patch accepts
  P-521 leaf chains when the client offers `ECDSA_SHA512`; the framework patch
  provenance is recorded in run metadata. Client run `51863209990` at
  `404ec40`: 437/437 finished, 92 passed, 6 expected_failed, 134
  expected_skipped, 0 unexpected skipped; all RSA-root and ECDSA-root P-521
  cases succeeded. Server run `51863212595` at `404ec40` with the `p521`
  credential: 437/437, 105 passed, 0 failed, 175 expected_skipped, 157 not
  attempted, 0 unexpected skipped.
- **Crypto fastp constant-time coverage.** Crypto commits `f841c32`, `5635110`,
  `c64eb53`, `2aa5984`, and `f213f8e` add P-384/P-521 deterministic signing
  memcheck on aarch64 generic NEON and x86_64 portable C plus forced
  MULX/AVX2 fields, declassify the fastp status and output, and leave
  IFMA/AVX-512 variants outside Valgrind. Crypto CI run `51866463389` at
  `f213f8e` passed both memcheck jobs. This repo's
  crypto pin is v0.1.0, so those crypto changes are not inherited until the pin
  moves; the tls docs state that boundary.
- **Current native AEAD capture.** `docs/research/perf/20261225-214140-launchpad-aead-backends/`
  at revision `346a8cd` records native 0.70-0.77x OpenSSL 3.5.9 across 4 KiB
  and 16 KiB AES-256-GCM seal/open; the older `94957db` capture is historical.
- **Qualification.** CI run `51862683236` at `404ec40` passed all jobs
  (x86_64 check, macOS, BoringSSL, integrations, distribution, and aarch64
  native). Consumer gate run for `404ec40` is green against handoff `c37657b`
  and z53 `ae6310c`; record
  `docs/research/CONSUMER_GATE/20261225-launchpad-404ec40/`. Client TLS-Anvil
  `51863209990`, server `51863212595`, and fuzz `51863216017` all ran at
  `404ec40`. The September `8814f1e` bounded handoff resource/recovery profile
  was not repeated; `PRODUCTION_READINESS.md` keeps that scope limit.
- **Docs and style.** Footprint numbers, the extraction contract, the
  `EstablishedClientSession` header, CHANGELOG, threat model, negative space,
  and conformance roadmap were updated for the new behavior. Human docs do not
  link this file.

## 2026-12-25 native production closure and release guard

Scope: the native backend coverage gaps left after the December audit
(`ccdabfd`), the production-readiness update, and the release guard in
`baskingspot/gh-actions` v0.16.0 (`02946f9`). Host launchpad Linux aarch64,
Zig 0.17.1, OpenSSL 3.5.9.

- **Release guard.** `gh-actions` v0.16.0 adds a `ci` job to
  `release-library.yml`; the `release` job needs it before it can create a tag
  or GitHub release. All library callers pin v0.16.0 (the deleted
  `release-probe` clone has no remote).
- **Native CI.** CI run `51811778852` at `ccdabfd`: x86_64 and macOS lanes plus
  the new aarch64 Linux `check-native` lane all passed. The aarch64 lane runs
  the native debug, safe, and fast suites, the OpenSSL baseline, and
  `conformance/ci-native`.
- **Native TLS-Anvil.** Client run `51811798600` at `ccdabfd`:
  437/437 finished, 92 passed, 6 expected failed, 134 expected skipped,
  0 unexpected skipped. The six expected cases are the DSA-root cases from #52;
  the same report shape as the libcrypto lanes. Server run `51811802247` at
  `ccdabfd`: 437/437 finished, 105 passed, 0 failed, 175 expected skipped,
  157 not attempted, 0 unexpected skipped. `anvil-client-c` stays libcrypto-only
  because the C ABI refuses native.
- **Fuzzing.** Run `51811806187` at `ccdabfd`: both `fuzz` (libcrypto) and the
  new `fuzz-native` job passed with the workflow's 10,000-iteration setting.
  The native root now includes `test/handshake_stateful_fuzz.zig` and
  `test/certificate_name_constraints_differential_test.zig`; the differential
  X.509 chain target is built separately with `-Dnative-oracle` so the native
  library and main test binary stay libcrypto-free, and runs in
  `just check-native` and `just fuzz-native-oracle` (local smoke passed at 100
  iterations).
- **P-521 Memcheck.** `scripts/check-memory.sh` skips P-521 only on arm64,
  where Valgrind's VEX cannot translate the fastp NEON engine. The x86_64
  `ci` job runs the P-521 tests under Valgrind.
- **Local validation.** `zig build test -Dcrypto=native` passed 1,154 tests
  (1,146 passed, 8 skipped), core root 16 passed, native socket-interop root 27
  tests (26 passed, 1 skipped); `just fuzz-native 1000` passed; `just
  check-approved-builds` passed; `just conformance/ci-native` passed.
- **P-521 conformance.** `f0eac33` adds P-521/SHA-512 server credentials to the
  conformance harness and three tests: a tlsfuzzer P-521 server handshake, a
  tls client verifying a P-521 certificate from OpenSSL, and an OpenSSL
  `s_client` exchange with the P-521 tls server. All pass on the native and
  auto-detected libcrypto builds; `just conformance/ci-native` passes.
  Native TLS-Anvil server run `51847379849` at `d8e1266` used the new `p521`
  credential input and finished 437/437 reports with 105 passed, 175 expected
  skipped, and 0 unexpected skips.
- **v0.11.1 release and consumer qualification.** `just qualify-candidate
  f8c0e05 ...` passed full against handoff `c37657b` and z53 `ae6310c`; the
  record is `docs/research/CONSUMER_GATE/20261225-launchpad-f8c0e05/`.
  `f8c0e05` passed CI run `51833065060` (push, including aarch64 Linux and
  macOS) and release run `51844076621` verified that green run before tagging
  v0.11.1. The release guard was refined in gh-actions v0.16.1 (`c696197`):
  release-library requires an existing completed green CI run for the exact
  release commit instead of running duplicate CI; callers add `actions: read`
  for that check.

## 2026-12-25 crypto v0.1.0 pin, December audit, and fixes

Scope: the `baskingspot/crypto` v0.1.0 pin (`39b8473`), the independent audit
of `39b8473` against base `ac38440`, and the fixes that followed in `73a412d`,
`76e0f81`, `b59ed08`, `d4b59b0`, `68f926d`, and `d460811`, plus the documentation
and evidence update. Host Linux aarch64, Zig 0.17.1, OpenSSL 3.5.9. Full finding
record: `docs/slop/reviews/2026-12-25-audit.md`.

- **CI at the pinned commit.** CI run `51756919434` at `39b8473` was green
  (12m22s), covering the crypto v0.1.0 pin and pointer-based `pkey` handles.
  The run is the newest CI evidence; no CI run covers the fix commits
  `73a412d..68f926d` or the documentation commit.
- **Audit.** Opus 5.6 reviewed five surfaces (claims/evidence, handshake,
  record/crypto, certificates/keys/trust, wrappers/C ABI) and Claude Mythos 5.2
  ran two targeted passes (handshake and record/crypto/wrappers). All seven
  reports returned FIX-FIRST; no critical defect was found. The claims pass
  found no exploitable engine defect and blocked on documentation, fuzz-gate,
  and evidence drift. Findings and resolution are itemized in the audit record;
  every actionable finding is fixed in the commits above except the documented
  limitations below. A verification pass at `d4cd2f8` confirmed the blocking
  and medium findings fixed and found two medium regressions (IPv4 name
  constraints and oversized-record EOF) plus five low items; `d460811` fixes
  them. No independent pass ran after `d460811`.
- **Fuzz gate history.** Scheduled `fuzz.yml` runs `47655253577` (12-06),
  `49150861513` (12-13), and `50611469262` (12-20) failed in `fuzz: stateful
  handshake model` with `expected 4, found 0`; the last green run was
  `46849984363` (12-02) at `7cfcfa7`. The oracle did not reset `ticket_burst`
  on non-empty server application data even though the engine resets both
  budgets by design. `68f926d` fixes the oracle, adds the 12-20 reproducer to
  the corpus, splits cache restore/save with `if: always()`, and adds the
  `fuzz-native` job. No green scheduled fuzz run exists at the fixed HEAD; a
  `workflow_dispatch` run must be recorded. The native fuzz root omits the
  stateful handshake, differential X.509 chain, and name-constraints/SAN
  targets; those run only in the libcrypto root.
- **TLS-Anvil and tlsfuzzer.** Latest known scheduled TLS-Anvil runs are client
  `51603330841` at `3757be8` and server `51348926437` at `f6e8307`, both green;
  both predate the crypto v0.1.0 pin and the audit fixes. The `anvil-client-c` C
  ABI job passed on all three backends in `50067049579` (at `47882c7`) and
  `51603330841` (at `3757be8`; three C summaries: 437/437 finished, 92 passed, 6
  expected failed, 0 unexpected skips). The native TLS-Anvil runs remain local
  at `7bb2ed1` (2026-12-02) with no committed capture. The newest tlsfuzzer
  evidence is CI run `51756919434` at `39b8473`. No TLS-Anvil or tlsfuzzer run
  covers the fixed HEAD.
- **Re-measured at fixed HEAD `68f926d` (aarch64-linux, native).** `zig build
  footprint` in `integrations/tls-nonblocking`: `Server` 1,312, `EstablishedSession`
  1,168, `Server.HandshakeScratch` 40,832, `Client` 1,360,
  `EstablishedClientSession` 1,216, `ClientHandshake` 3,456,
  `Client.HandshakeScratch` 71,904, `SocketClient` 34,928 bytes. A path-dependency
  probe measured `tls_std.Client` 67,808, `tls_std.Server` 67,776, `Client.Scratch`
  71,584, `Server.Scratch` 39,008 bytes. `ClientHandshake` 3,456 and
  `ServerHandshake` 3,632 are the current handshake engines; `EstablishedSession`
  1,168 and `EstablishedClientSession` 1,216.
- **Test counts at fixed HEAD `d460811`.** `zig build test -Dcrypto=native
  --summary all` passed: main root 1,150 tests (1,142 passed, 8 skipped), core
  root 16 passed, native socket-interop root 27 tests (26 passed, 1 skipped).
  `zig build test -Dcrypto=openssl --summary all` passed: 1,269 tests (1,260
  passed, 9 skipped), with `errq-alloc-check` and `encrypted-pem-check` passing.
  `just test` and `just lint` passed in `integrations/tls-std` and
  `integrations/tls-nonblocking` on both backends; `just lint` passed at the
  root. `zig build footprint` and `just doc` were not rerun after `d4cd2f8`.
- **Consumer qualification.** `just qualify-candidate` passed the v0.11.0
  candidate `de4fb15` against handoff `86a9b0d` and z53 `decc2c6` with a full
  green result and no gaps; the record is
  `docs/research/CONSUMER_GATE/20261225-launchpad-de4fb15/`.
- **Unresolved limitations documented in the same change.** Client
  post-handshake reassembly of NewSessionTicket/KeyUpdate split across records is
  not implemented (client second-flight fragmentation is fixed); native
  TLS-Anvil matrix and aarch64-linux CI lanes are not added; the native fuzz
  root omits the three targets above; P-521 tests are skipped under Linux arm64
  Memcheck via `scripts/check-memory.sh --skip=P-521`; consumer qualification
  has no committed record after `8814f1e` and the post-candidate features
  (ML-DSA, standalone ML-KEM, P-521, v0.10.0 state rewrite, December fixes) are
  listed beside the candidate claim; trust-store loaders have different policies
  (`tls_std` keychain/fixed paths vs `tls_nonblocking.anchors` explicit
  `SystemOptions`, no env read, colon `SSL_CERT_DIR` unsupported); AES-GCM TX
  application data stops at `2^24` records with automatic KeyUpdate one record
  before in the wrappers and RX enforces only the u64 wrap; crypto v0.1.0 fastp
  (56 KiB stack) and fastpq (reserve 192 KiB) are vendored C/assembly compiled in,
  with non-fork-safe lazy curve init, affected-Intel speculative-store-bypass
  caller requirement, and an 8-slot work pool with `page_allocator` fallback so
  not every primitive buffer is caller-owned. The crypto package records two
  independent reviews at `3527720` and `0c7fc5a`; this audit covers the tls
  integration at `39b8473` plus fixes and does not qualify the fixed HEAD.
  Anchor lookup still parses every bundle certificate on each lookup and the
  loader keeps byte-identical duplicate roots; no ThreadSanitizer lane covers
  the shared `key_update_obligation` field on split `tls_std` halves.
- **Evidence correction.** The 2026-12-10 entry below states "RX never owns TX
  state" for split `tls_std` halves. At `39b8473` the client control-record path
  copied the whole engine and wrote TX fields back, which `73a412d` fixed by
  committing directional fields only; the statement is true only after that
  fix.

## 2026-12-23 P-521/SHA-512 ECDSA routing (#237)

Scope: `baskingspot/crypto` pin `b4745c8` to `607c447`, P-521/SHA-512
CertificateVerify, chain verification, private-key loading, and capability
gating. Base revision `70340c3`; host Linux aarch64, Zig 0.17.1, OpenSSL 3.5.9,
AWS-LC 5.15.0, BoringSSL 0.20261105.0.

- `P-521/SHA-512` is advertised for CertificateVerify and certificate chains
  only where `backend.supportsCurve(.p521)` and
  `backend.supportsScheme(.ecdsa_p521_sha512)` hold (compiled fastp). P-521
  signing and verification route through `backend.p521.publicKeyFromRaw` and
  `backend.sign.verify`, with uncompressed SEC1 keys only.
- A P-521/SHA-512 root-intermediate-leaf fixture, a CertificateVerify
  sign/verify test with tamper rejection, and an in-memory P-521 server
  handshake (the client verifies the chain and CertificateVerify; the server
  processes the client Finished) run on every lane with fastp compiled. Both
  the chain and CertificateVerify routing were mutation-checked: forcing the
  P-521 branch to the P-384 scheme fails the new tests.
- The ClientHello wire goldens and the OpenSSL replay archive were regenerated
  for the P-521 scheme added after P-384. `just check`, `just check-native`,
  `just check-backends`, `just check-approved-builds`, `just lint`,
  `just integrations-ci`, `just examples-ci`, `just capi-ci`,
  `just bench-adapter-test`, `just consumer-gate-selftest`,
  `just conformance/ci`, and `just check-memory` passed locally. Memcheck skips
  the `P-521` test names because Valgrind's arm64 VEX aborts translating the
  vendored fastp P-521 NEON engine (a `genSpill_ARM64` assertion); the other
  lanes run them.
- No OpenSSL interop, TLS-Anvil, or tlsfuzzer row exercises P-521 yet.

## 2026-12-15 crypto update and readiness audit

Scope: `baskingspot/crypto` pin `af398b05` to `1724bec`, `stdx` v0.7.0 to
v0.9.0, native ML-KEM-1024 and `secp384r1_mlkem1024`, native RSA-PSS
CertificateVerify signing and RSA private-key loading, and the
`PRODUCTION_READINESS.md` audit. Base revision `81ec4d6`; host Linux aarch64,
Zig 0.17.1, OpenSSL 3.5.9, AWS-LC 5.15.0, BoringSSL 0.20261105.0.

- `just ci` passed. It included Memcheck with zero errors in the test and
  benchmark lanes, the auto-detected OpenSSL conformance suite (143 passed, 1
  skipped), `check-backends` on AWS-LC and BoringSSL, `check-approved-builds`,
  the integrations, examples, C ABI, bench adapter tests, consumer-gate
  selftest, and distribution smoke.
- `just conformance/ci-native` passed with 143 passed and 1 skipped. The
  skip is the negative `secp384r1_mlkem1024` offer control, now skipped because
  native supports the group. Native RSA-PSS key-loading and handshake cases
  run instead of being named unsupported, and the native tlsfuzzer matrix
  passes all three RFC 10024 hybrid groups.
- Native tests cover standalone ML-KEM-1024, all three RFC 10024 hybrid
  groups, RSA-PSS CertificateVerify signing, and RSA PKCS#8/PKCS#1 private-key
  loading. Encrypted PEM remains rejected on every backend because the `tls`
  loaders have no password input (#114).
- Measured aarch64-linux footprints moved with crypto's expanded ML-KEM key
  handles and cached AES-GCM tables: `tls_std.Client` 223,776 bytes,
  `tls_std.Server` 85,248, `Server.Scratch` 56,224, and `EstablishedSession`
  2,272. The ceilings in `integrations/tls-std/src/root.zig` and
  `src/test/handshake_server_scenarios.zig` were updated to the measurements.
- Readiness cross-checks: the latest scheduled all-backend TLS-Anvil runs were
  client run `48673013618` at `a641fbd` and server run `48405495156` at
  `a87e192`; each completed 437 cases per role on every backend with zero
  unexpected results. The C ABI grading job was added in `2ea9b74` after the
  2026-12-10 client run and has not run yet. `baskingspot/http` now pins
  `tls` v0.6.1 (`ae4efee`); its CI run `49653060815` passed on ubuntu-26.04
  and macos-26 with h2spec over the TLS readiness example.
- The only committed native-vs-libcrypto performance comparison is
  `docs/research/perf/20261127-095500-launchpad-aead-backends/` at revision
  `94957db`. It predates this crypto revision and was not retaken.

## 2026-12-10 standalone ML-KEM groups (#258)

Scope: standalone `mlkem768` and `mlkem1024` key exchange, opt-in client and
server policy, selection ahead of hybrids, HRR, and foreign-peer interop. Base
revision `23d0c80`, feature tree dirty and uncommitted. Host: Linux aarch64,
Zig 0.17.1, OpenSSL 3.5.9. No commit is claimed. General conformance ran under
`just ci`; neither TLS-Anvil nor tlsfuzzer exercised standalone ML-KEM groups.

Final local gates:

- `just ci`: finished with exit 0 after a complete rerun. Its OpenSSL root had
  1172 passed, 9 skipped. Native debug, safe, fast, and baseline roots each had
  1031 passed, 32 skipped, plus 10 core-root passes and 26 passed, 1 skipped in
  the native socket-interop root. Approved-only OpenSSL and AWS-LC each had
  1087 passed, 94 skipped.
- `just check-backend-aws-lc` finished its complete recipe inside `just ci`:
  1171 passed, 10 skipped, benchmark build 8/8, example build 6/6, conformance
  build 11/11, and 23 pytest passes. `check-backends` then ran the smaller
  AWS-LC Zig test step with the same 1171/10 result.
- `just check-backend-boringssl` finished its complete recipe after `just ci`:
  1165 passed, 16 skipped, benchmark build 8/8, example build 6/6, conformance
  build 11/11, and 23 pytest passes. `check-backends` had already run the
  smaller BoringSSL Zig test step with the same 1165/16 result.
- `just integrations/tls-nonblocking/ci`: 5 and 68 tests passed.
  `just integrations/tls-std/ci`: 1, 2, 6, 7, and 49 tests passed, including
  the footprint assertion. `just integrations/tls-ktls/ci`: 5 passed and 11
  skipped on this host. All three recipes' formatting, lint, and build steps
  completed.
- Memcheck completed with zero errors in both the test and benchmark lanes;
  evidence was retained under `zig-out/memory.IDm5pv`.
- General `just conformance/ci`: the auto/OpenSSL backend run reported 140
  passed, 1 skipped, 1 unsupported; the native run reported 138 passed, 4
  unsupported. The Anvil report/adapter/server/client pytest slices passed 45,
  15, 11, and 11 tests respectively. These runs did not offer standalone
  ML-KEM.
- `just lint`: green, including the no-tls-owned-allocation scan.

Review follow-up changed the client slot count to track implemented groups,
made direct-core standalone key ownership transactional, ordered standalone
shares by `kem_groups`, counted every framed ClientHello2 share entry, removed
the raw root export, and made the Anvil wrapper reject standalone group names.
The first full `just ci` attempt stopped at `check-approved-builds` because an
approved-only zero-slot array was still indexed; comptime guards fixed it and
the complete rerun above passed.

Measured native `tls-std` footprints are Client 153,712 bytes against the
153,760 ceiling, Server 83,840 against 83,904, and Server plus Scratch 137,952
against 138,016. Native has one standalone slot because it implements only
ML-KEM-768. The two server ceilings deliberately retain 64 bytes of headroom.

The OpenSSL `s_server` and `s_client` standalone-group tests ran rather than
skipped on all three libcrypto lanes. The local `openssl list -tls-groups`
query reported MLKEM768 and MLKEM1024. Native completed only ML-KEM-768 in
memory; ML-KEM-1024 correctly remained unavailable there.

Approved-only rows deliberately exclude standalone ML-KEM for now. The pinned
`crypto` backend's `supportsParameterSet` returns false for both parameter sets
in approved-only builds. That predicate encodes the RFC 10024 composition
verdict, not the FIPS 203 primitive verdict. The tls consistency assertion
requires every advertised standalone row to imply `supportsParameterSet`; it
was not weakened, and tls does not special-case the predicate.

Mutation checks, each restored before the final green runs:

- `mlkem1024` changed from `0x0202` to `0x0203`: `NamedGroup wire identifiers`
  failed with expected 514, found 515.
- ML-KEM-768 server share length changed from 1088 to 1087:
  `standalone ML-KEM group sizes` failed with expected 1088, found 1087.
- Standalone encapsulation returned a 31-byte secret: the round-trip test
  failed with expected 32, found 31.
- Both standalone and primitive ciphertext-length checks removed: the new
  wrong-length test got `LibcryptoFailed` instead of `MalformedKeyShare`.
- Non-KEM groups returned `KemGroupUnavailable` instead of `InvalidKemPolicy`:
  both policy tests failed on the expected error.
- Duplicate rejection disabled: both policy tests got success instead of
  `InvalidKemPolicy`.
- Backend support ignored: the capability test got true instead of false, and
  `ServerConfig.validate` got success instead of `KemGroupUnavailable`.
- A standalone group was inserted into the approved row while the consistency
  assertion was temporarily bypassed only for this mutation: the approved-row
  test failed on the unexpected group. Assertion and row were both restored.
- The second standalone ClientHello share was omitted: the wire round-trip
  failed with expected 2 shares, found 1.
- Standalone selection was skipped: both in-memory group tests selected
  `x25519_mlkem768` instead of the standalone group, the HRR test did not
  receive HRR, and the OpenSSL-driven server interop test failed.
- Standalone retry-share recognition was disabled: the ML-KEM-1024 HRR test
  failed with `IllegalParameter` when the server received ClientHello2.
- Empty defaults were bypassed: the default-policy test negotiated `mlkem768`
  and failed its expected `x25519_mlkem768` assertion.
- Standalone interop configuration was reversed: the OpenSSL-driven client
  test received a peer alert and the server test saw `OpenSslClientFailed`.
- Registry-sized client slots were restored temporarily: the capability test
  failed with expected 1, found 2, and the native `tls-std` footprint test
  failed at the 153,760-byte client ceiling.
- Standalone keys were published before the start phase check: the rejected
  direct-core start failed with expected `mlkem768`, found `mlkem1024`.
- Standalone keys were assigned before encoding: the failed-start cleanup test
  found a non-null slot instead of the required empty slots.
- Standalone shares were emitted in caller array order rather than advertised
  order: the opposed-order encoder test failed with expected `mlkem768`, found
  `mlkem1024`.
- Framed-entry counting was removed: the unknown-entry parser test failed with
  expected 2, found 0. Recognized-only retry counting was restored temporarily:
  the ClientHello2 unknown-extra-entry test got success instead of
  `IllegalParameter`.

## 2026-12-07 ML-DSA coverage and client auth (#245, #250)

Scope: the evidence behind the ML-DSA readiness row and the coverage work in
#250. Base revision `ac38440`, clean tree. Host: Linux arm64, Zig 0.17.0,
OpenSSL 3.6.5, AWS-LC 5.11.0, BoringSSL 0.20261020.0, Python 3.15 with the
conformance `uv` lock.

Lane totals at `ac38440` (all green):

- OpenSSL: 1130 passed, 9 skipped.
- Native: 996 passed, 27 skipped in the main root; 26 passed, 1 skipped in the
  socket-interop root (Ed25519 and ML-DSA cases; the filter is
  `--filter=Ed25519,ML-DSA`); 10 passed in the core root.
- AWS-LC: 1129 passed, 10 skipped. BoringSSL: 1124 passed, 15 skipped.
- Approved-only: 1065 passed; the four OpenSSL interop ML-DSA tests skip.

New evidence:

- `src/test/mldsa_wycheproof.zig` runs all 631 cases of the three Wycheproof
  `mldsa_XX_verify_test.json` files at `C2SP/wycheproof@c0cfeee`. Composition
  per file: valid/empty-ctx 75/77/69, valid/non-empty-ctx 2, invalid/empty-ctx
  98/126/165, invalid/non-empty-ctx 5, acceptable 0. Mutation: a verify that
  accepts everything fails all three tests at tcId 6.
- `src/test/interop.zig`:
  - `OpenSSL s_server -Verify accepts a tls ML-DSA-65 client certificate`:
    guarded by signing with the P-256 key under the ML-DSA certificate, which
    makes s_server answer with a peer alert.
  - `OpenSSL s_client presents an ML-DSA-65 client certificate to a tls
    server`: guarded by making `verifyMlDsa` fail, which turns this test and
    the in-memory client-auth test red. The `verifyMlDsa` mutation does not
    affect the `-Verify` test, where OpenSSL does the verifying.
- `conformance/tests/test_tls13.py::test_tls13_ml_dsa_65_handshake_and_application_echo`:
  offers only ML-DSA-65 and lets tlslite verify the CertificateVerify with
  `dilithium_py`. Mutation: signing the wrong content fails at
  `ExpectCertificateVerify` ("Signature verification failed").
- TLS-Anvil: the pinned v1.5.3 excludes MLDSA44/65/87 from its implemented
  lists; `docs/research/TLS_ANVIL_MLDSA.md` records the jshell check. No
  Anvil run with ML-DSA was attempted; such a run would have no common
  signature scheme to negotiate, so no Anvil artifact for it exists.
- FIPS: `docs/research/PQC_FIPS_PROVIDER.md` records that no validated
  provider with ML-DSA is available here, with the commands.

## 2026-12-02 native TLS-Anvil both roles and #52 attribution (#243)

Scope: the native backend's TLS-Anvil client and server mutation results, the
case-level attribution of the two client partial failures to #52, and local
end-to-end coverage of `ServerHello.legacy_version` (RFC 8446 §4.2.1) and
unknown `NewSessionTicket` extensions (RFC 8446 §4.6.1). The base revision is
`7bb2ed1`, clean tree. The host is Linux arm64 with Zig 0.17.0, OpenJDK 21.0.12,
and the pinned TLS-Anvil jar from `conformance/zig-out/tools/`.

Commands, each after `rm -rf conformance/cache`:

- `just conformance/anvil-client-native --output-folder /tmp/tls-anvil-native-client -testPackage de.rub.nds.tlstest.suite.tests.client.tls13.rfc8446`
- `just conformance/anvil-server-native --output-folder /tmp/tls-anvil-native-server -testPackage de.rub.nds.tlstest.suite.tests.server.tls13.rfc8446`
- `just conformance/anvil-report-dir <run dir>` for each

Client (`report.json`, `Running: false`): `TotalTests 65`, `FinishedTests 65`,
`StrictlySucceededTests 35`, `ConceptuallySucceededTests 2`, `DisabledTests 26`,
`PartiallyFailedTests 2`, `FullyFailedTests 0`, `TestSuiteErrorTests 0`,
`TestCaseCount 182`. Normalized counts: `passed 37`, `failed 2`,
`expected_failed 2`, `expected_skipped 26`, `unexpected_skipped 0`,
`not_attempted 0`, `unexpected []`. Case level: 163 strictly succeeded, 7
conceptually succeeded, 12 fully failed.

Server (`report.json`, `Running: false`): `TotalTests 73`, `FinishedTests 73`,
`StrictlySucceededTests 43`, `ConceptuallySucceededTests 0`, `DisabledTests 30`,
`PartiallyFailedTests 0`, `FullyFailedTests 0`, `TestSuiteErrorTests 0`,
`TestCaseCount 247`. Normalized counts: `passed 43`, `failed 0`,
`expected_failed 0`, `expected_skipped 30`, `unexpected_skipped 0`,
`not_attempted 0`, `unexpected []`. Per-test results: 43
`STRICTLY_SUCCEEDED`, 30 `DISABLED`, nothing else.

The 12 client failures are exactly the two partial classes, 6 cases each:
`client.tls13.rfc8446.SupportedVersions.invalidLegacyVersion` and
`client.tls13.rfc8446.NewSessionTicket.ignoresUnknownNewSessionTicketExtension`.
Every one of the 12 carries `CERTIFICATE.ROOT = DSA` with an RSA leaf of 1024,
2048, or 4096 bits, in the adapter's `failure_combinations` and in the run's
`results/*/_testRun.json` `FailureInducingCombinations`. The other six cases in
each row strictly succeeded: three `ROOT = RSA` and three `ROOT = ECDH_ECDSA`,
covering `RSA_PSS_RSAE_SHA256`, `RSA_PSS_RSAE_SHA384`, and
`RSA_PSS_RSAE_SHA512` over AES-128-GCM, AES-256-GCM, and ChaCha20-Poly1305.
No ED25519-root combination appears in either row's derivation. The failure
alerts are `Alert(FATAL,BAD_CERTIFICATE)` and workflow aborts describing a
failed `SendAction`; both are the DSA chain rejection sampled in #52, not the
behaviors the test names.

Skip list: `*RecordSizeLimit*` matched nothing in either run and its stated
reason ("outside the supported surface (#34)") no longer holds now that RFC
8449 negotiation is implemented, so that entry was deleted. Re-normalizing both
runs after the deletion left every count unchanged and only shortened
`unmatched_skip_patterns`.

Local regression coverage added in `src/test/handshake_client_scenarios.zig`:
`handleRecord: ServerHello legacy_version 0x0301 still completes the handshake`
drives the engine's own server core with a `ServerHello` whose handshake
`legacy_version` byte was rewritten to 0x01, so the CertificateVerify and
Finished authenticate the doctored transcript and the client reaches
`isConnected()`. `handleRecord: unknown NewSessionTicket extension is ignored
midstream` completes a real client/server handshake, exchanges data both ways,
then feeds a peer-encrypted `NewSessionTicket` carrying extension type 0x7f2a
and asserts the ticket is surfaced and the client keeps sending data.

Mutation checks, each restored afterwards (the full suite runs as
`zig build test -Dcrypto=auto`; the default `-Dcrypto=native` build compiles
only the native test roots and does not include these files):

- Making `server_hello.parse` reject any `legacy_version` other than 0x0303
  failed the new legacy-version test plus the pre-existing parse test.
- Making `NewSessionTicket.parse` reject unrecognized extensions failed the new
  ticket test plus the two pre-existing parse tests.

## 2026-11-26 external PSK (#227)

Scope: the client external-PSK entry point, the RFC 8446 §7.1 binder labels,
PSK-only server flight, certificate fallback, and binder rejection. The base
revision is `935a61b`. The host is Linux arm64 with Zig 0.17.0 and OpenSSL
3.6.5.

RFC 8446 §7.1 requires `ext binder` for an external PSK and `res binder` for
resumption. This prevents byte-identical ClientHellos from the two client entry
points. `PskEntry.kind` tells the server which label to verify. Its default and
`PskEntry.init` preserve resumption behavior for existing callers.

The focused OpenSSL-backend runs passed three `External` tests, five
`external` tests, all 37 `PSK` tests, and four `selectPsk` tests. The PSK-only
test decrypts the server flight and accepts exactly EncryptedExtensions
followed by Finished. It also exchanges application data in both directions
with `server_credentials == .none`. The HRR tests cover a valid external binder
and a tampered ClientHello2 binder. Another test proves that a bad first
identity aborts before a later valid identity. The final `just fmt`, `just
lint`, and `just ci` runs passed on Linux arm64.

Mutation checks, each restored afterwards:

- Disabling the `InvalidPskBinder` return made the tamper test fail at
  `expectError`: the server returned a ServerHello instead.
- Changing the external binder kind to `.resumption` made the ClientHello test
  fail on the assertion that the two binder labels produce different binders.
- Changing the external obfuscated age from zero to one made the same test fail
  on the prefix comparison at the age field.
- Hardcoding `.resumption` in the ClientHello2 binder patch made the valid HRR
  test fail with `InvalidPskBinder` during ClientHello2 selection.

The review follow-up also raised the borrowed-identity cap from 256 to the u16
extension bound (the practical cap is the 2^14-byte ClientHello record), added empty-identity and short-key rejection, and wiped binder secrets on
both client and server paths. A second review found the missing whole-message
bounds. The final tests accept an exact 2^14-byte ClientHello, reject the next
byte, reject extension-length overflow, and reject an HRR cookie that pushes
ClientHello2 over 2^14 bytes. Removing either record check made its test accept
the oversize message. Substituting `BufferTooShort` for either extension error
made the corresponding test fail on the expected error. The low-level
`encodeWithPsk` wrapper also returns `ExtensionTooLong` instead of reaching
`unreachable`.

No OpenSSL-peer or NVMe/TCP external-PSK interop run covers this change.

## 2026-11-23 native default (#199)

Scope: the default backend, its standalone integration and conformance defaults,
and the production warning. The base revision is `dd080e9`. The host is Linux
arm64 with Zig 0.17.0 and OpenSSL 3.6.5.

Bare `zig build`, `zig build test`, and `zig build test-bin` selected native.
The default suite passed 347 tests with 12 skips. The selected core regression
binary passed 12 tests with one skip. `file zig-out/bin/test` reported a static
aarch64 executable. `ldd` printed `not a dynamic executable`. `readelf -d`
reported no dynamic section. `nm -u` listed only the linker-generated `_DYNAMIC`
symbol. A scan for undefined libcrypto-family symbols returned no matches.

The explicit auto control passed 1,068 tests with six skips. Its installed test
binary linked `libcrypto.so.3`. The no-flag `just conformance/tlsfuzzer` run
selected native and passed 132 cases with four named exclusions. Three require
RSA private-key signing. One requires ML-KEM-1024.

The first full gate exposed a coverage error in `conformance/ci`. Its auto test
build passed, but its pytest dependency rebuilt with the new native default.
The new `tlsfuzzer-auto` recipe names `-Dcrypto=auto`. The corrected control
passed 134 cases with one ordinary skip and one named OpenSSL exclusion. The
RSA signing and ML-KEM-1024 cases passed in that lane.

All four no-flag examples completed native handshakes and application-data
exchanges. The native C ABI guard exited 1 with `-Dcapi requires a libcrypto
-Dcrypto backend`. The default native approved-only guard exited 1 with
`-Dcrypto-approved-only=true is unsupported with native`.

The final `just ci` passed after the auto-control fix. `just distribution-ci`
also passed from an isolated fetched package for the core, nonblocking, std,
and kTLS modules.

## 2026-11-22 native key loading review fixes (#218)

Scope: the review findings on the native PEM and DER loader. The base revision
is `613a8bb`. OpenSSL 3.6.5 produced every fixture. The compressed SEC1 and
P-384 SEC1 sections reproduce their documented `openssl ec` command byte for
byte, and the `EC PARAMETERS` section is the block `openssl ecparam -genkey`
writes.

Four changes, each with a test that failed before it:

- The loader reads every PEM block and returns the first key block. Before, a
  non-key first block returned `UnsupportedPemLabel`. The test builds both
  layouts the way they arise: the `EC PARAMETERS` block from
  `openssl ecparam -genkey` followed by the SEC1 key, and `server.crt` followed
  by `server.key`.
- A compressed SEC1 public key is decompressed before the point comparison, so
  `openssl ec -conv_form compressed` output loads. A hybrid point returns
  `error.UnsupportedPointFormat`.
- A scalar of zero or at least the curve order returns `error.InvalidPrivateKey`
  on the SEC1/PKCS#8 load path and on `privateKeyFromP256Scalar`. `IdentityElement`
  is the underlying verdict, and the loader translates it.
- `PrivateKey.fromDer`, `fromPem`, and `fromP256Scalar` no longer advertise
  `error.DeterministicNonceUnsupported`, and `fromDer`/`fromPem` no longer
  advertise `error.UnsupportedKeyScheme`. `InvalidPrivateKey` stays out of
  `SignatureError` because the handshake error tables are one table for every
  backend and libcrypto reports the same input as a provider failure (#88).

Mutation checks, each restored afterwards:

- `continue` to `return error.UnsupportedPemLabel` for a non-key block failed
  the layout test at the `privateKeyFromPem` call.
- Rejecting `0x02`/`0x03` failed the compressed-point test.
- Removing the point comparison failed the mismatch assertion.
- Restoring `error.LibcryptoFailed` in `privateKeyFromP256Scalar` failed the
  scalar test at the zero-scalar assertion, and the same mutation on the P-384
  path failed it at the SEC1 P-384 case.

Test counts: native suite 331 passed, 0 failed, 13 skipped of 344. Default
backend suite 1,039 passed, 0 failed, 6 skipped of 1,045.

## 2026-11-21 native PEM and DER private keys (#216)

Scope: native PKCS#8 and SEC1 key loading, plus the server startup path. The
base revision is `05dad15`. OpenSSL 3.6.5 generated the new fixtures. DER lives
as base64 text in `tests/fixtures/fixtures.txtar`; no binary fixture entered the
tree.

The reproduction changed `examples/in_memory_handshake.zig` to read
`tests/fixtures/server.key` before constructing its credentials. On the base,
`zig build example-in_memory_handshake -Dcrypto=native --summary all` failed in
`privateKeyFromPem` with `error.UnsupportedPrimitive`. No ClientHello ran. The
same example passed on the default backend before the fix.

After the change, that native command loaded the file through `fromPemAuto`
and paired it with `server_cert_der`. The handshake completed with ALPN `h2`,
followed by a `ping`/`pong` exchange. The example also pairs explicit `fromPem`
and `fromDer` credentials before it starts the server.

Six backend tests cover every added container and the existing key fixtures.
They pin:

- CRLF handling and mismatched PEM labels.
- Truncated base64 and invalid DER lengths.
- Encrypted keys and unsupported curves.
- Curve conflicts and public key conflicts.

Each malformed or unsupported class has its own asserted error. The native
suite passed 328 tests with 13 skips in Debug, ReleaseSafe, and ReleaseFast.
The default suite passed 1,036 tests with six skips.

The mutation check restored `error.UnsupportedPrimitive` to both public loading
functions. All six new tests failed: 322 passed, six failed, and 13 skipped.
The restored implementation returned the suite to 328 passed and zero failed.

Root `just ci` exited zero. This covered every required gate. The new
server-from-PEM handshake is native-to-native in memory. Existing OpenSSL
interop passed separately. No new OpenSSL-peer case combines that peer with PEM
startup.
## 2026-11-22 RSA review follow-up (#220)

Review found two P2 defects in the chain PR. The first rejected unrestricted
RSASSA-PSS public keys on every backend. The second loaded captured-chain
anchors at the real clock instead of the fixture clock.

The new unrestricted fixture uses the default `openssl genpkey -algorithm
RSA-PSS` output. Its SubjectPublicKeyInfo contains only the algorithm OID.
OpenSSL accepts the certificate. Reintroducing the old parameter requirement
fails with `CertificateHasUnrecognizedObjectId`. Optional parameters restore
verification on native and OpenSSL. The certificate signature still requires
the TLS PSS parameters.

The captured-chain helper builds the trust bundle from committed DER at
`public_chain_now_sec`. The PEM anchor files are gone. A mutation that loaded
GlobalSign R1 at 2033 failed with `CertificateIssuerNotFound`. Loading at the
fixture time restored all three chains. This prevents the 2028 and 2029 anchor
expirations from breaking the test.

The changelog records the stricter default-backend parsing and public API
changes. `PubKeyAlgo.rsassa_pss` is optional. The two unused RSA `fromBytes`
helpers remain removed.

## 2026-11-22 native RSA-PSS CertificateVerify (#215, verification half)

Scope: `rsa_pss_rsae_sha256/384/512` verification on the opt-in native
backend. RSA signing remains disabled. The base is the chain-half commit
`f3618ac`. The host is Linux arm64 with Zig 0.17.0 and OpenSSL 3.6.5.

The #217 PSS parameter parser now has one shared implementation,
`parseRsaPssParameters`. Certificate chains retain and check those parameters.
CertificateVerify constructs them with `PssParameters.forTls(Hash)` because its
wire format carries no DER parameters. Both paths use `matchesTls`. The reuse
was clean: no second PSS parameter parser or verifier exists.

The shared `PSSSignature.verifyDer` enforces exact signature length, key size,
and the TLS parameter constraints. MGF1 uses the scheme hash. Salt length
equals the digest length. The trailer must be `0xbc`. Native advertises all
three PSS verification schemes and no RSA signing. The default remains `auto`.

The committed Wycheproof v1 files cover 108 SHA-256 cases, 141 SHA-384 cases,
and 179 SHA-512 cases. All 428 expected results match. Explicit truncation,
empty, and oversized signatures return `CertificateSignatureInvalidLength`.
The existing salt-20 CertificateVerify fixture also rejects on native.

The libcrypto differential covers all three hashes. Both implementations
accept each original CertificateVerify signature. Both reject the same
final-octet tamper. Libcrypto configures PSS padding, MGF1 with the scheme
hash, and salt length equal to the digest length.

Three native-client wire cases negotiate RSA-PSS with OpenSSL and exchange
application data. OpenSSL runs the SHA-256 and SHA-384 cases. Native runs all
three. The current RSA server exclusions require `private_key` support, not
verification. Native has no RSA private-key loading or signing, so those three
cases remain named exclusions. The older two-exclusion report had one RSA-PSS
case and one ML-KEM-1024 case. #217 later added two more RSA server cases.

Mutation checks produced these failures before restoration:

- Using salt 20 made the wrong-salt CertificateVerify test return void instead
  of `SignatureVerificationFailed`.
- Requiring trailer `0xbd` made Wycheproof tcId 1 fail with
  `CertificateSignatureInvalid`.
- Accepting an oversized PSS signature made the exact-length test return void
  instead of `CertificateSignatureInvalidLength`.

Each focused test passed again after restoration.

Root `just ci` exited zero. The native suite ran 348 tests with 336 passed and
12 skipped. The OpenSSL suite ran 1,061 tests with 1,055 passed and six
skipped. Native conformance ran 131 cases with four named exclusions. Three
require RSA private-key loading. One requires ML-KEM-1024. OpenSSL
conformance ran 133 cases with one skip and the SHA-512 capability exclusion.

Not run: full TLS-Anvil, the external consumer gate, and `just distribution-ci`.
The default backend remains `auto`.

## 2026-11-22 native RSA certificate chains (#215, chain half)

Scope: RSA public-key parsing and PKCS#1 v1.5 certificate verification on the
opt-in native backend. RSA CertificateVerify remains disabled. The base
revision is `aec98ec`. The host is Linux arm64 with Zig 0.17.0 and OpenSSL
3.6.5.

The red control ran before the capability change. The captured `google.com`
chain failed in `verifyChainCertificateSignatureAlgorithms` with
`error.CertificateSignatureAlgorithmRejected`. The failure came from the
RSA-signed cross root, not from an ECDSA leaf or intermediate.

The implementation retains the existing in-tree RSA verifier. A new
`verifyDer` entry point enforces signature length equality before the
fixed-size public operation. SPKI parsing now requires NULL parameters for
`rsaEncryption`. RSASSA-PSS SPKI parsing retains the hash, MGF1 hash, salt
length, and trailer field. Chain verification checks those parameters against
the TLS scheme. RSAPublicKey INTEGERs must be positive and minimally encoded.
The RSA module exposes verification only. Its public operation is private, and
comments explain why public-data variable-time code must not move to a signing
path.

The committed Wycheproof v1 revision is
`65ca494727a52944c204441c860b039e6786b99b`. Each SHA-256, SHA-384, and
SHA-512 file ran all 259 cases. The suite accepted every `valid` case and
rejected every `invalid` case. It also rejected each `acceptable` missing-NULL
case through strict DigestInfo DER comparison. The total is 777 cases.
Additional checks rejected a one-octet truncation, an empty signature, and a
one-octet extension with `CertificateSignatureInvalidLength`.

The captured chains came from `google.com`, `www.cloudflare.com`, and
`example.com` on 2026-11-22. Each test uses committed DER and a fixed validation
time. Each chain anchors at the RSA issuer of its cross-signed root. This proves
the RSA modular exponentiation path rather than only the capability gate.
GlobalSign R1 and AAA Certificate Services are the two issuer anchors.
OpenSSL verified the same complete chains during capture.

The libcrypto differential covers ten certificate links from those chains.
Both implementations accepted every original signature. Both rejected the same
final-octet signature tamper. The differential includes the RSA cross-root
signatures and all ECDSA links.

Two generated certificates cover RSASSA-PSS SubjectPublicKeyInfo. The matching
SHA-256/MGF1-SHA-256/salt-32 key verifies. A key constrained to salt 20 fails
with `CertificateSignatureAlgorithmMismatch` under a salt-32 TLS signature.

Mutation checks produced these failures before restoration:

- Changing the SHA-256 DigestInfo OID made Wycheproof tcId 1 fail with
  `CertificateSignatureInvalid`.
- Accepting an oversized signature made the exact-length test return void
  instead of `CertificateSignatureInvalidLength`.
- Ignoring the SPKI salt constraint made the salt-20 test return void instead
  of `CertificateSignatureAlgorithmMismatch`.
- Accepting a negative RSAPublicKey modulus made the DER test return the
  unsigned magnitude instead of `CertificateFieldHasWrongDataType`.

Each focused test passed again after restoration.

Root `just ci` exited zero. The native suite ran 345 tests with 332 passed and
13 skipped. The OpenSSL suite ran 1,058 tests with 1,052 passed and six
skipped. Native conformance ran 129 cases with four named exclusions. Three
exclusions require RSA-PSS CertificateVerify. One requires ML-KEM-1024. The
new RSA-signed ECDSA chain case passed without an exclusion. Libcrypto
conformance ran 131 cases with two skips.

A native `tls-std` client used the system trust store for three public HTTPS
exchanges. The command built `integrations/tls-std/examples/tls_client.zig`
with `-Dcrypto=native`, then sent an HTTP/1.0 GET to each host. Google returned
`HTTP/1.0 301 Moved Permanently`. Cloudflare and example.com returned
`HTTP/1.1 200 OK`. Every run printed `handshake complete`, the peer certificate
count, and `verification: system bundle`.

Not run: full TLS-Anvil, the external consumer gate, and `just distribution-ci`.
The default backend remains `auto`.

## 2026-11-04 caller-driven readiness server (#167)

Scope: the `tls_nonblocking.Server` integration. The base revision is `b7de721`.
The integration and this record share one commit. The host is Linux arm64 with
Zig 0.16.0. The independent peer is OpenSSL 3.6.5.

The integration gate ran `just ci` from `integrations/tls-nonblocking/`.
All 19 tests passed. The same 19 tests passed with AWS-LC and BoringSSL headers
and libraries selected through their devshell pkg-config paths. OpenSSL builds
also passed in ReleaseSafe and ReleaseFast. Twenty repeated Debug runs each
passed all 19 tests.

Root `just ci` completed with exit status zero. The gate included the isolated
package smoke test and all integration gates. The package smoke compiled
`tls_nonblocking` without a libxev or testingx dependency in the consumer cache.

A manual Memcheck run used the integration test executable from
`zig build test -Doptimize=ReleaseFast -Dcpu=baseline --verbose`. The run selected
`openssl-memcheck` through `LD_LIBRARY_PATH`, as the root memory gate does.
Valgrind 3.27.1 reported these results:

```text
testingx: 19 passed, 0 failed, 0 skipped (of 19 total)
in use at exit: 0 bytes in 0 blocks
total heap usage: 31,074 allocs, 31,074 frees, 2,289,957 bytes allocated
ERROR SUMMARY: 0 errors from 0 contexts (suppressed: 0 from 0)
```

The initial native-CPU Memcheck attempt stopped on an unsupported instruction
inside `Io.Threaded.init`, before any test ran. The baseline build avoided that
Valgrind limitation. Neither run changed the library source.

The public API tests cover these contracts:

- The handshake progresses under one-byte transport fragments and each TLS 1.3 cipher suite.
- A fragmented ClientHello spans record boundaries, including its handshake header.
- A stalled connection slot does not block another handshake.
- ALPN exposes `h2`, absent negotiation, and disjoint-list rejection.
- Plaintext remains pinned across partial consumption and unrelated TX progress.
- One output record bounds application acceptance and preserves partial sends.
- A KeyUpdate response precedes later application output, even while plaintext remains borrowed.
- Early data uses a distinct borrowed event before client Finished authentication.
- Half-close preserves the opposite direction, and EOF without `close_notify` reports truncation.
- Peer alerts abort without further output, and local errors defer a fatal alert behind existing output.
- Buffer admission rejects short storage, and teardown preserves caller ownership.

The OpenSSL test uses a real TCP socket. The adapter calls `recv` and `send` with
`MSG_DONTWAIT`. It caps reads at seven bytes and writes at three bytes. It checks
ALPN, echoed bytes, and authenticated close without the in-tree client engine.

Regression checks produced the expected failures before their fixes:

- A fatal peer alert left 52 queued bytes. The test required zero outbound bytes.
- Borrowed plaintext blocked a required KeyUpdate response. The test expected `need_output` and received `application_data`.

Mutation checks removed the plaintext input guard and replaced truncation with
`closed`. The pin tests then observed 16,645 writable bytes instead of zero.
The EOF tests then received `closed` instead of `UnexpectedEof`. The original
code restored all tests to green.

`zig build footprint` reported these Linux arm64 sizes:

| Component | Bytes |
| --- | ---: |
| `Server` | 19,464 |
| RX record buffer | 16,645 |
| TX record buffer | 16,645 |
| ClientHello reassembly | 32,772 |
| Slot with alignment | 85,528 |

The slot excludes shared credentials and optional client-certificate storage.
Libcrypto owns its backend allocations. The driver owns no allocations and
performs no transport I/O.

The HTTP readiness consumer and its TLS `h2spec` runs are outside this evidence.
Issue #167 remains open until that consumer passes on Linux and macOS.

## 2026-11-18 caller-driven readiness client (#190)

Scope: `tls_nonblocking.SocketClient` against OpenSSL 3.6.5 on Linux arm64 with
Zig 0.17.0. The base revision is `cd58fea`. The external process is `openssl
s_server`; no in-tree TLS peer participates in these tests.

The normal integration test gate runs both new tests without a skip. One
generates a certificate with a `ztls.server.test` SAN, loads its PEM as the
client's trust anchor, and requires hostname verification and `h2` ALPN. An
`Io` operation wrapper caps reads at seven bytes and writes at three bytes
during the handshake and application exchange. OpenSSL prints two exact client
messages that the test waits for, so the peer decrypts both directions.

OpenSSL receives `K` on stdin and emits `KeyUpdate(update_requested)`. The
client consumed only three bytes of an earlier application record at that
point. A socket-readiness wait forces the KeyUpdate to precede the next server
plaintext write. The test drains the old plaintext tail, decrypts new-epoch
plaintext, and sends a new client message. OpenSSL's trace must record the
client's later `KeyUpdate(update_not_requested)`. The same connection then
sends the client's `close_notify`, receives the peer's authenticated close,
and exits zero.

The alert test offers only `http/1.1` to a server restricted to `h2`. The
client fails initialization with `PeerAlert` and retains the exact
`no_application_protocol` description after cleanup. This is OpenSSL's alert,
not the synthetic alert in the loopback suite.

Root `just integrations-ci` passed. It includes the nonblocking package's
`just ci`, which runs lint, 52 integration tests plus five module tests, and
the footprint report. The same 52 and five tests passed separately in
ReleaseSafe and ReleaseFast. Root `just lint` also passed. The new socket tests
were therefore green in Debug, ReleaseSafe, and ReleaseFast with zero skips.
Ten more consecutive Debug runs each passed all 52 integration tests.

The first root `just ci` attempt failed at
`src/crypto/backend_primitive_tests.zig:1026` because
`backend.sign.supportsDeterministicNonce` does not exist. `origin/main`
`cd58fea` had the same failure in GitHub run 44363233997. A follow-up in this
change selects deterministic ECDSA directly by signature scheme. RSA-PSS stays
in random mode. OpenSSL `just test` then passed 1,002 tests with five skips.
The BoringSSL backend check passed 996 tests with eleven skips. Root `just ci`
then passed, including AWS-LC with 1,003 passes and four skips.

Mutation checks against the new assertions:

- Changing the KeyUpdate response request bit made the new-epoch read fail.
- Replacing the client's `close_notify` with `user_canceled` made the clean-close
  assertion fail with a truncation error.
- Replacing the retained peer alert with `unexpected_message` failed the
  OpenSSL `no_application_protocol` equality check.
- Disabling the seven-byte and three-byte caps failed the capped-read assertion.

Every mutation restored its original code. The three optimization-mode suites
above ran after restoration. `zig build footprint` reported these Linux arm64
sizes:

| Component | Bytes |
| --- | ---: |
| `Client` | 3,712 |
| Client RX record buffer | 16,645 |
| Client TX record buffer | 16,645 |
| Client handshake reassembly | 65,536 |
| Client slot with alignment | 102,544 |
| `SocketClient`, including buffers and reassembly | 102,816 |

The socket size excludes trust anchors, credentials, and backend allocations.
The downstream HTTP client suite did not run against this revision. Its
existing loopback evidence remains bound to its pinned TLS revision.

## 2026-11-19 native ML-KEM-768 hybrid key exchange (#199)

Scope: native ML-KEM-768, `x25519_mlkem768`, and `secp256r1_mlkem768`.
The base revision is `240bf37`. The host is Linux arm64 with Zig 0.17.0 and
OpenSSL 3.6.5.

Native advertises both ML-KEM-768 groups for clients and servers. ML-KEM-1024
and `secp384r1_mlkem1024` remain unsupported in both roles. Direct requests
return `UnsupportedPrimitive`. The public capability queries run in the native
suite and enforce this split.

The native KEM uses `std.crypto.kem.ml_kem.MLKem768`. A private handle stores
the 64-byte FIPS 203 seed. The implementation expands the seed for public-key
export and decapsulation. It wipes every expanded key. Peer handles own a copy
of the 1,184-byte encapsulation key. No native KEM operation allocates memory.

`std.crypto.kem.hybrid` implements C2PRI rather than RFC 10024 concatenation.
Its shared secret also depends on the classical ciphertext and public key.
The native backend therefore supplies pure ML-KEM to `hybrid_kex.zig`. The
existing module retains the RFC 10024 wire layout and secret order.

`just check-native` ran Debug, ReleaseSafe, ReleaseFast, and a baseline-CPU
native suite. Every native run discovered 332 tests, passed 319, failed none,
and skipped 13. The baseline-CPU libcrypto run discovered 1,025 tests, passed
1,019, and skipped six. `ldd` printed `not a dynamic executable` for the native
test binary.

The baseline libcrypto lane runs these two new differentials alongside the
five from the earlier native slices:

- `backend.native differential: ML-KEM-768 secrets match libcrypto in both roles`
- `backend.native differential: ML-KEM-768 hybrid groups match libcrypto in both roles`

The pure differential uses two deterministic seeds. It exports the expanded
FIPS 203 private key from std and imports it into OpenSSL. Both backends carry
the same private and public key pair. Each case compares public keys and pure
ML-KEM secrets byte for byte. Encapsulation runs on each backend, and the other
backend decapsulates the ciphertext.

The hybrid differential uses two more deterministic seeds and both groups.
Each case covers a native client with an OpenSSL server, then a native server
with an OpenSSL client. It compares client shares, combined secrets, and all
four handshake and application traffic secrets. The traffic-secret comparison
uses the native and libcrypto SHA-256 schedules independently.

The negative tests cover a tampered ciphertext, a wrong encapsulation key, and
a non-canonical encapsulation key. FIPS 203 implicit rejection returns a
pseudorandom secret for the first two cases. The tests require a secret
mismatch because no decapsulation error exists for those cases. Non-canonical
input returns `IdentityElement` before backend import.

A mutation changed the first native encapsulation secret byte without changing
the ciphertext. The pure differential failed on that byte at the
native-server/OpenSSL-client comparison. The hybrid differential failed on the
same byte of the 64-byte combined secret. Both focused tests passed after
restoration.

No test completes a full native handshake. The native root excludes the full
handshake harness, and the differential does not add a two-backend handshake
peer. No macOS comparison ran. The same-key tests use OpenSSL's raw private-key
API, so the AWS-LC and BoringSSL lanes skip them.

`UV_PYTHON_INSTALL_DIR="$PWD/.tmp/uv-python" just ci` passed on the change.
The uv override selected a writable worktree-local Python directory. It changed
no crypto option.

## 2026-11-19 native wire evidence and capability controls (#199)

Scope: native OpenSSL interop, malformed EC points, and capability exclusions.
The base revision is `5e409b3`. The host is Linux arm64 with Zig 0.17.0 and
OpenSSL 3.6.5.

The focused native command built `conformance/` with `zig build -Dcrypto=native`.
It ran `test_tls13.py`, `test_tls13_mlkem.py`, `test_openssl_interop.py`,
`test_malformed_key_share.py`, and `test_capability_markers.py` under `-v`.
The run collected 43 cases. It passed 41 and reported two named `UNSUPPORTED`
cases. The exclusions are RSA-PSS CertificateVerify and
`secp384r1_mlkem1024` server key exchange. The complete default-backend control
passed every supported case, including all six new wire cases. Its two
inverse-marker cases produced ordinary skips. No default backend changed.

The client harness loads a caller-selected PEM anchor through `TLS_CA_FILE`.
Its `TLS_CLIENT_GROUP` control adds P-384 or hybrid key material to an offer.
OpenSSL supplies the independent peer in the OpenSSL interop cases.

Chain and hostname evidence has three cases:

- A trusted chain and `localhost` hostname complete a handshake and exchange application data.
- `wrong.example` produces `CertificateHostMismatch`. OpenSSL receives `certificate_unknown`.
- An unrelated trust anchor produces `CertificateIssuerNotFound`. OpenSSL receives `unknown_ca`.

A native client negotiates `x25519_mlkem768` with an OpenSSL server restricted
to `X25519MLKEM768`. With OpenSSL restricted to X25519, the same native offer
falls back and exchanges data. With OpenSSL restricted to P-521, no shared
group exists. The client receives `PeerAlert` and retains `handshake_failure`.

OpenSSL restricted to P-384 proves native P-384 key exchange. A P-384 OpenSSL
certificate proves native ECDSA P-384 CertificateVerify and chain verification.
Both successful cases exchange application data.

Direct native tests cover an off-curve point, the SEC1 infinity encoding,
and a truncated uncompressed point. Each class runs on P-256 and P-384 for
both ECDH and ECDSA. ECDH returns `IdentityElement`. ECDSA returns
`InvalidEncoding`. The ECDSA infinity case initially returned
`SignatureVerificationFailed`. `crypto/ecdsa.zig` now rejects identity during
key decoding. An ECDH mutation replaced malformed points with the base point.
The ECDH test failed by receiving success instead of `IdentityElement`.
Restored code passed all native tests.

A separate Python socket server parses the ClientHello and requires the selected
group. It then sends a hand-built ServerHello with an invalid key share and
reads the client's alert record. For both P-256 and P-384, off-curve, infinity,
and wrong-length inputs produce the exact bytes `15 03 03 00 02 02 2f`.
The final two bytes are fatal `illegal_parameter`. Off-curve input returns
`IdentityElement`. Infinity and wrong lengths return `UnsupportedKeyShareGroup`.
EOF or another alert fails the test. A mutation mapped both error paths to
`decode_error`. All six cases then failed on the alert byte: `0x32` replaced
the expected `0x2f`. Restored code passed the focused and complete gates.

The native RSA-PSS-only offer initially produced `illegal_parameter`.
ClientHello parsing now raises `NoCommonSignatureScheme`. Its alert mapping
is `handshake_failure`, while CertificateVerify scheme faults retain their
existing mappings. Restoring the old mapping made the wire control fail by
receiving `illegal_parameter`. The restored control passed.

The ML-KEM negative control generates a real 1,665-byte
`secp384r1_mlkem1024` key share. A native server rejects the unsupported offer
with `handshake_failure`. This control and the RSA control run beneath
`requires_capability_false` on the native lane. They skip on capable backends.

Five marker tests prove these harness contracts:

- The string-valued `backend` entry cannot satisfy `requires_capability`.
- An empty marker produces an error.
- A false boolean capability reports `UNSUPPORTED` through a fixture user property.
- `pytest.skip("UNSUPPORTED fake")` remains an ordinary skip.
- `requires_capability_false` runs only when its capability is false.

A TLS-Anvil client run selected package
`de.rub.nds.tlstest.suite.tests.client.tls13.rfc8446`. It discovered 65 tests.
Feature extraction saw X25519, P-256, ECDSA-SHA256, and ECDSA-SHA384 offers,
but reported no supported TLS version. It disabled all 65 cases in 4.716
seconds. `KeyShare.rejectsPointsNotOnCurve` did not execute. This attempt is
not TLS-Anvil evidence. The primitive and wire tests above cover the requested
point classes without that gap.

The default Zig suite passed 1,022 tests and skipped six. The native Debug
suite discovered 335 tests, passed 322, and retained 13 accounted skips.

`UV_PYTHON_INSTALL_DIR="$PWD/.tmp/uv-python" just ci` passed. Every native
mode passed 322 tests with 13 skips and no failures. The complete native
conformance run collected 127 cases, passed 125, and reported two named
exclusions. The complete default conformance run passed 125 with two
inverse-marker skips. The full gate included all backends, integrations,
memory checks, and lint. The native test binary printed `not a dynamic
executable` under `ldd`.

## 2026-11-19 native EC key exchange and signatures (#199)

Scope: native P-256/P-384 key exchange, ECDSA CertificateVerify, and
certificate-chain signatures. The base revision is `21d7c0a`. The host is
Linux arm64 with Zig 0.17.0 and OpenSSL 3.6.5.

`just check-native` ran Debug, ReleaseSafe, ReleaseFast, and a baseline-CPU
native suite. Every native run discovered 312 tests, passed 300, failed none,
and skipped 12. The baseline-CPU libcrypto run discovered 1,019 tests, passed
1,014, and retained five existing skips. `ldd` printed `not a dynamic
executable` for the installed native Debug test binary.

The native skips include the ten from the primitive-backend slice. This slice
adds a skip for the native-side ECDH self-comparison. It also skips
`fuzz: CertificateVerify verification only with well-formed messages` because
that corpus loads an RSA certificate under the native no-RSA policy.

Five differentials run in the libcrypto portion of `check-native`:

- `backend.native differential: X25519 shared secret matches libcrypto`
- `backend.native differential: P-256 and P-384 ECDH match libcrypto`
- `backend.native differential: AEAD ciphertext and tags match libcrypto`
- `backend.native differential: product HMAC and HKDF match across backends`
- `backend.native differential: ECDSA P-256 and P-384 cross-verify with libcrypto`

The new ECDH test checks four deterministic pairs per curve. Both sides derive
every public key. Each side then consumes the other side's public key and
matches its shared secret byte for byte in both directions. The ECDSA test uses
RFC 6979 output from `crypto/ecdsa.zig` on the native side. Libcrypto verifies
it through `ECDSA_verify`. In the other direction, libcrypto produces a fresh
signature through `ECDSA_sign`, and native verifies it. Both directions also
pass through the TLS CertificateVerify message verifier. A wrong message and a
tampered signature fail under native verification on both curves.

Mutation checks made each new differential fail for its intended reason:

- Changing byte zero after native ECDH failed the linked/native comparison at
  that byte.
- Changing the final native ECDSA byte failed in `ECDSA_verify`.
- Changing the final byte from libcrypto's `ECDSA_sign` failed in the native
  `ecdsa.zig` verifier.

The restored implementation passed both focused differentials and the complete
`check-native` recipe. No mutation remains in the tree.

The native root also includes the existing certificate tests. Focused named
runs passed `parse: validates leaf-intermediate-root chain`, `parse: Ed25519
self-signed certificate verified via std.crypto`, the native ECDSA contract,
and the native RSA/ML-KEM unsupported-capability contract. The chain uses the
real leaf and intermediate DER in `tests/fixtures/fixtures.zig` and the root in
`tests/fixtures/chain/root.crt`. The Ed25519 fixture is real self-signed DER.
The 30 PEM files under `docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/` all contain
RSA signatures, so they cannot exercise this slice without violating its RSA
non-goal.

Review follow-up implemented native certificate/key pairing instead of
returning `InvalidEncoding` for every input. The comparison parses exact DER,
checks the SubjectPublicKeyInfo algorithm and named curve, and compares the
derived SEC1 public key. Genuine mismatches return false. P-256 and P-384 use
the same path. Other certificate algorithms are mismatches rather than parser
failures.

The P-256 fixture test accepts `server_ecdsa_scalar` with
`server_ecdsa_cert_der`. It rejects the client ECDSA certificate and an RSA
certificate. Garbage DER and a trailing byte return `InvalidEncoding`. A
mutation returned false for every certificate and failed the matching
assertion. A second mutation returned true and failed the mismatch assertion.
The restored focused test passed.

The differential host is Linux arm64. No macOS comparison ran locally. The
existing `check-native` CI job runs on Ubuntu, not macOS.

`UV_PYTHON_INSTALL_DIR="$PWD/.tmp/uv-python" just ci` passed on the change.
This included all native modes, OpenSSL, AWS-LC, BoringSSL, approved-profile
suites, memory checks, integrations, and conformance. The uv override selected
a writable worktree-local Python directory. It changed no crypto option.

## 2026-11-19 native primitive backend (#199)

Scope: the opt-in `-Dcrypto=native` primitive backend. The base revision is
`e382517855ecbe0814dc8f4f7fc223f339ebd030`. The host is Linux arm64 with Zig
0.17.0 and OpenSSL 3.6.5.

`just check-native` ran Debug, ReleaseSafe, ReleaseFast, and a baseline-CPU
suite. Each native run discovered 112 tests, passed 102, failed none, and
skipped ten. A baseline-CPU libcrypto suite ran the native differentials against
std's software-AES path. `zig build test-bin -Dcrypto=native` installed the Debug
binary. `ldd zig-out/bin/test` printed `not a dynamic executable`; the binary has
no dynamic dependencies. `check-native` is also a dependency of root `just ci`.

These ten native-lane skips are intentional:

- `aws-lc aead deinit clears inline context`
- `approved: chacha20_poly1305_sha256 excluded from the approved cipher_suites`
- `approved: x25519 excluded from the approved group capability`
- `approved: certificate_signature_schemes cover the FIPS 186-5 signature families`
- `approved: hybrid groups disabled in the approved capability table`
- `approved: approved capabilities are a subset of the default capabilities`
- `decrypt: failed auth exposes backend failure buffer behavior`
- `backend.native differential: X25519 shared secret matches libcrypto`
- `backend.native differential: AEAD ciphertext and tags match libcrypto`
- `backend.native differential: product HMAC and HKDF match across backends`

The three differentials run on the default OpenSSL lane instead. Both default
and `-Dcrypto=openssl` discovered 1,014 tests: 1,009 passed, none failed, and
five existing tests skipped. X25519 compares shared secrets. AEAD compares
ciphertexts and tags for lengths 0, 1, 15, 16, 17, 127, 128, 129, 255, 256,
and 300 on every suite, under both native and baseline CPUs.

HMAC and HKDF use the product types in `hmac.zig` and `hkdf.zig`. The test
constructs the same TLS schedule over native and libcrypto SHA-256/SHA-384.
No libcrypto HMAC or HKDF call exists in this comparison. The removed native
module aliases did not carry product coverage.

Valgrind initially found undefined reads in std's protected software AES.
`aes/soft.zig` filled only the requested blocks before encrypting a wider
bitsliced batch. The native AES adapter fills the unused blocks with zeros.
`aes_gcm_native.zig` follows std's AES-GCM composition over std's AES, GHASH,
and CTR primitives. After that change, the native ReleaseFast baseline suite
has zero Memcheck errors. Root `just check-memory` also reports zero errors for
the unit and benchmark targets.

A mutation flipped the first native AES-GCM tag bit. The default differential
failed on that byte: libcrypto produced 0x42 and native produced 0x43. Restoring
the tag production restored the passing suite.

The native test root includes the shared backend facade tests, native Ed25519
vectors, AEAD and record tests, HMAC, HKDF, and X25519. It excludes the
handshake root in src/test.zig and the libcrypto-only companion file. Native
capabilities declare P-256/P-384, ML-KEM, RSA, and CertificateVerify unsupported.
The C ABI rejects the native option because its headers and contract remain
libcrypto-based.

Explicit AWS-LC and BoringSSL selections pass too: 1,010 passes/four skips and
1,003 passes/eleven skips, respectively. A fresh native test build with an empty
PATH also passes, so that path does not invoke pkg-config.

Root `just ci` completed with exit status zero. `UV_PYTHON_INSTALL_DIR` named a
worktree-local directory because the host's uv Python directory is root-owned.
This changed only uv's installation location; every CI recipe and crypto choice
remained at its default.

## 2026-11-22 native opt-in limits and backend CI (#199)

Scope: native stays opt-in, the TLS-Anvil backend lanes, and the measured
capability limits. The base revision is `ec50147`. The host is Linux arm64 with
Zig 0.17.0 and OpenSSL 3.6.5. The default remains `auto` throughout.

`just check` covered the explicit OpenSSL release lanes in Debug, ReleaseSafe,
and ReleaseFast. The native opt-in suite passed 322 tests with 13 skips, plus three
core regressions from #213. `zig build test-bin -Dcrypto=native` installed a
static binary. `ldd zig-out/bin/test` printed `not a dynamic executable`.

The workflow harness build passed for OpenSSL, AWS-LC, and BoringSSL with each
backend named explicitly. Each backend also passed with `-Dcrypto=auto` and its
own `PKG_CONFIG_PATH`. The Anvil server and client recipes resolve to
`zig build -Dcrypto=auto`. The workflows pass `CRYPTO_BACKEND` to their explicit
harness builds. This removes the old OpenSSL/header-family mismatch.

Root `just ci` completed with exit status zero. It covered the Debug OpenSSL
unit lane, native in all three optimization modes, AWS-LC, BoringSSL, the
approved profiles, lint, examples, the C ABI example, all integrations, and
Memcheck. Native conformance passed 126 cases with named RSA-PSS and
`secp384r1_mlkem1024` exclusions. The auto-detected OpenSSL control passed 126
cases with two inverse-marker skips. `just distribution-ci` also passed for
the core, nonblocking, std, and kTLS modules from an isolated fetched package.

The no-argument epoll example uses an embedded P-256 certificate and scalar on
native. The default `auto` path retains its RSA PEM fixture and key-loading
coverage. PEM overrides remain available on explicit libcrypto builds. All four
examples passed with `-Dcrypto=native` and with the default `auto` backend.
Native `tls_std` measured 152,176 bytes for `Client`, 83,840 for `Server`, and
136,256 for `Server` plus `Scratch` on aarch64. The coarse ceilings cover those layouts. The exact caller-buffer delta
assertions stayed unchanged.

A clean temporary `baskingspot/http` clone at `c32a46d` used a local archive of
this implementation. Its dependency declared `.crypto = .native` for the first
run. These commands each exited 1 with
`error: CertificateSignatureAlgorithmRejected`:

```sh
zig build example-curl -Doptimize=ReleaseFast -- -s https://google.com/
zig build example-curl -Doptimize=ReleaseFast -- -s https://cloudflare.com/
zig build example-curl -Doptimize=ReleaseFast -- -s https://example.com/
zig build example-curl -Doptimize=ReleaseFast -- -s https://baskingspot.dev/
```

Changing only that dependency option to `.crypto = .openssl` made all four
commands exit 0. The failure comes from RSA signatures in the chains, not from
the leaf key type. A future native default requires http to select its libcrypto
backend explicitly. This change does not alter http or any backend default.

Native RSA chain verification remains gated by #215. PEM/DER private-key import
remains gated by #216, so a native server cannot load its key from a file.
ML-KEM-1024 and native TLS-Anvil catalogue execution remain separate gaps.

## 2026-12-05 post-quantum key exchange default and review rounds

`c722a52` turned RFC 10024 hybrid key exchange on by default. Two review rounds
(four roles each) audited it; their reports and the triage live in
`docs/slop/reviews/2026-12-05-pqc-*`. Follow-ups landed as `7b3d72e`,
`bd93e63`, `6bea765`, `56093cd`.

Suite counts at `bd93e63` (Debug): OpenSSL 1108 passed / 0 failed / 9 skipped
(of 1117); AWS-LC 1107/0/10; BoringSSL 1102/0/15; native 334/0/6 of 340 plus
the 13- and 10-test modules; approved-only 1048/0/69. `just lint`,
`just capi-ci`, `just integrations-ci`, `just examples-ci`, and
`just conformance/ci` passed on the change.

Mutation checks, each run against a copy of the tree and restored afterwards:

- Remove `Server.negotiatedGroup`'s `.connected` arm → the in-memory default
  policy test and an interop test fail (null unwrap).
- Same for the client → the fallback test and interop fail.
- Pin `Client.Connected.group` to `.x25519` → default-policy test and interop
  fail.
- Delete `provideServerHelloWithSecret`'s group recording → four core tests
  fail through `acceptClientFinished`.
- Delete either RFC 8446 §4.1.4 check in `acceptHelloRetryRequestStaged` →
  the matching core test fails with the asserted error (`found .x25519`,
  `found .secp384r1`).
- Make `deriveFor` derive P-384 on every call → both hybrid-matrix tests fail
  on the P-384 derivation assertion.
- Make `initDeferredWithP384` derive eagerly → the HRR matrix and the P-384
  unit test fail.
- Revert the hybrid-first ordering in `client_hello.zig` → the layout test
  fails.
- Flip one byte of `replay_inputs.zig` → the replay gate fails with
  `AuthenticationFailed`.

The replay fixture was found broken, not merely stale. From 2026-07-04 the
recording client sent an extra P-256 key share, so the committed transcript no
longer matched the replayed ClientHello, and the bandwidth check was hidden by
`catch unreachable` under ReleaseFast. `bd93e63` regenerates the capture from
OpenSSL 3.6.5, pins both halves of the ClientHello in `replay_inputs.zig` (the
P-256 share was drawn from the RNG), adds `insecure_no_chain_anchor` to match
the capture, and adds a gate test that runs on every `just test`. The four
historical captures with useless `BenchmarkClientHandshakeReplay` rows are
annotated in `docs/research/PERFORMANCE.md`; the capture files themselves are
unchanged.

Evidence gaps: native runs no `ClientHandshake.zig` tests (#249); the stateful
fuzz harness still pins the classical first flight (#248); approved-only skips
the core HRR acceptance tests because it has no hybrid group, with the
unadvertised-group rejection test staying build-independent.

## How this document works

- **The evidence log.** The status page states the claim. This file records
  what was run and what it produced. Older sections are kept as written; the
  dashboard below reflects the state when it was last updated, not today.
- **Living document.** It changes when the evidence behind a claim changes.
- **Work items live in GitHub Issues.** This doc references canonical issue
  numbers. It does not duplicate their bodies.
- **Consistency is enforced, not hoped for.** Cited issue numbers must resolve,
  and active work cited from committed files must point at open issues.

## Status vocabulary

| Token | Meaning |
|---|---|
| `PROVEN` | Claim is backed by reproducible, CI-gated evidence. |
| `PARTIAL` | Some evidence exists; known gaps remain, enumerated below. |
| `UNPROVEN` | Believed true, but no systematic evidence. The dangerous state. |
| `NONE` | Not implemented / not started. |
| `AUDIT NEEDED` | Not yet assessed in this document — recon pending. |

---

## Definition of Done

tls is production-ready when all six pillars are `PROVEN` and one immutable
candidate passes the qualification gates below. Evidence applies to its recorded
revision, not automatically to later commits.

1. **Correctness** — provably conformant to TLS 1.3. Every normative MUST in
   RFC 8446 is mapped to a passing test or an explicit, documented out-of-scope
   decision. "We have test suites" is not proof; a claims-to-evidence matrix is.
2. **Ergonomics** — the Sans-I/O API is demonstrably pleasant to use, proven by
   complete, working client *and* server examples across io_uring, epoll, and
   `std.net.Stream`. "Works everywhere" is shown, not asserted.
3. **Performance** — tls is measurably competitive with (ideally faster than)
   OpenSSL libssl and rustls, with reproducible benchmarks across a hardware
   matrix, and a documented methodology proving the comparisons are
   apples-to-apples. This pillar is the project's reason for existing.
4. **Providers** — aws-lc, BoringSSL, and bring-your-own libcrypto are
   supported behind a clean provider seam, each validated through the same
   correctness and interop gates as the default backend.
5. **Marketing flair** — the positioning story (why tls over libssl) is told
   clearly, backed by the Pillar 3 numbers.
6. **User docs** — external users can adopt tls from getting-started through
   API reference and integration guides without reading the source.

---

## Readiness Dashboard

| Pillar | Status | One-line |
|---|---|---|
| 1. Correctness | `PROVEN` | Immutable candidate `8814f1e` passes six terminal TLS-Anvil profiles, both consumer suites, negative controls, and bounded resource/recovery checks (#121–#122). Caller responsibilities and unsupported profiles remain explicit. |
| 2. Ergonomics | `PROVEN` | CI-gated examples and the macOS integration lane cover both roles across io_uring, epoll, kqueue-backed `std.Io`, and blocking streams. Core and wrapper APIs expose hybrid capabilities and reject invalid local policy before key generation or wire I/O (#105). `tls-std` (#77) gates plain and mTLS OpenSSL interop in both directions. |
| 3. Performance | `PROVEN` | n=10 captures on x86_64 (c7i.2xlarge), aarch64 (c7g.2xlarge), and macOS (Apple M1 Max) with formal CIs (p=0.000): tls beats libssl on every comparable app-data row on all three platforms and rustls on all AES-GCM rows; regression gate committed. |
| 4. Providers | `PROVEN` | OpenSSL, AWS-LC, and BoringSSL pass all six terminal TLS-Anvil profiles at `8814f1e`. Malformed ML-KEM keys produce `illegal_parameter`, while provider faults remain `internal_error`. Captures remain revision-bound. |
| 5. Marketing | `PROVEN` | README leads with the proven performance story (n=10, both architectures, honest ChaCha20 loss) and the adversarial security posture; the why-tls narrative and headline benchmarks are on the front door, backed by PERFORMANCE.md. |
| 6. User docs | `PROVEN` | One fetched package exposes core plus the Zig 0.16 integration modules (#79). Isolated consumer gates and `docs/content/_index.md` cover dependency wiring, hybrid capability checks, borrowed lifetimes, cleanup, drive loops, and integrations (#105). |

---

## Production candidate qualification

**Qualification is `PROVEN` for the recorded consumer profiles.**

The immutable candidate is `8814f1e55642a7ce73841779ca0b25e530d31ef8`.
Its package hash is `tls-0.0.0-SHHDXrSfIgAt79mZaiELvsf6SMaWI9Z-UxL0eTwGV85r`.
The candidate also contains the consumer-gate controller.
Later documentation commits do not change the qualified revision.
Only handoff and z53 participate. Kafka is abandoned and outside this gate.

| Gate | Evidence and limits |
|---|---|
| #118 — certificate path length | The selected-path fix has public-path regressions, mutation controls, and OpenSSL differential results. Candidate CI `35504413278` passes. |
| #119 — consumer compatibility | The upgrade gate replaces both original dependency pins and returns full/green. Final consumer revalidation passes separately. Broken imports fail both consumers. The hostname-removal control fails two final z53 authentication tests. |
| #120 — TLS-Anvil | Six terminal runs cover both roles and all three providers at the replacement candidate. Each accounts for 437 cases with zero unexpected results. |
| #121 — resources and recovery | Pool, descriptor, reconnect, partial-write, reset/EOF, backend restart, and supported rotation checks pass. Memory reports contain no unexplained failures. The AWS-LC retention is fixed provider thread/RNG state, not a zero-byte result. |
| #122 — certificate residuals | Public-path regressions reject unprocessed critical extensions and malformed SAN wrappers. The replacement candidate passes the provider, compiler, consumer, and conformance gates. |

The [consumer archive](https://github.com/baskingspot/tls/tree/cc60accc41b8fc134b64a598854bdd5c92d1321c/docs/research/CONSUMER_GATE/20260920-launchpad-8814f1e/) binds commands, revisions, dependency pins, toolchains, and raw public results.
Private handoff source and source-bearing traces remain in its owning repository.
Public summaries bind the private archive by commit and hashes.
The evidence branch and qualified consumer source branch are separate.

| Consumer | Qualified source revision | Resource profile |
|---|---|---|
| handoff | `bc3567bd94695084cd30ec12226e28256a740732` | Linux aarch64, kernel 7.2.3, Zig 0.16.0, AWS-LC 5.5.0 |
| z53 | `4f63930672a3af9cec53c8588007ec566886847d` | Linux aarch64, kernel 7.2.3, Zig 0.16.0, OpenSSL 3.6.4 |

The separate upgrade capture uses the original handoff `557ba42` and z53 `499c41a` revisions.
It passes with a full classification after dependency replacement.
The final consumer revisions already pin the candidate.
Their green manifests remain partial revalidation records, not evidence of a pin change.
Together, these captures prove dependency replacement and the final consumer profiles without a classification override.

handoff passes 66 Zig tests, 55 Python tests, and four TLS/plaintext builds.
Its source CI `35508762043` passes all four jobs.
z53 passes four portable tests and 100 native tests, with one recorded skip.
Its source CI `35509559619` passes Linux aarch64, Linux x86_64, and macOS aarch64.

The handoff runtime capture covers eight bounded phases:

- Byte-exact 16 KiB and 1 MiB echoes, plus 130 connections at concurrency 16.
- Twenty KeyUpdates, STARTTLS, PROXY v2, and both half-close directions.
- Thirty-two incomplete handshakes, overflow refusal, reset/EOF cleanup, and authenticated reconnect.
- Wrong-hostname rejection and owned-backend restart.
- Actual five-minute certificate rotation, replacement-certificate authentication, and continued traffic on the original connection.

Python TLS clients authenticate the fixture and hostname.
The raw OpenSSL KeyUpdate and half-close peers do not authenticate the certificate.
The proxy holds 74 descriptors at the full 32-slot boundary.
Every phase returns proxy/backend counts to 10/4.
The maximum final proxy sample is 9,812 KiB, below the predefined 65,536 KiB bound.
These are functional resource checks, not throughput measurements or proof of indefinite stability.

The pool test checks four high-water reuse cycles without further pool allocation.
Both pool-return mutations fail.
Two consumer reload regressions fail before their fixes.
The runtime rotation capture exercises the actual production timer.
An initial driver failure captured a transient readiness descriptor as its baseline.
The corrected sampler has a failing first-snapshot mutation. The failed capture remains intact in the private archive.

The handoff memory executables pass 62 proxy and four backend tests.
The proxy retains 1,232 reachable AWS-LC bytes in five blocks, with zero definitely, indirectly, or possibly lost bytes.
Its strict all-leak-kinds command exits 99 with five reachability contexts and no suppressions.
Standalone main-thread probes retain the same blocks after one and 512 RNG calls.

A joined worker that makes 512 calls frees every allocation and reports zero errors.
The allocation stacks identify fixed thread, error-queue, entropy, and RNG state.
This classification applies only to those stacks and counts.
Eight `close(-1)` warnings remain in the raw proxy log.
The backend test executable reports zero errors and zero live bytes.

The final z53 regression completes four authenticated reset/reconnect cycles without runtime allocator growth.
After each fault, it checks descriptor recovery, vacant TLS ownership, and free transaction slots.
The ownership-removal mutation fails with `TlsOwnershipNotReleased`.
A retained-descriptor mutation fails with `expected 9, found 10`.

Its diagnostic Memcheck run records 13,629 allocations and 13,629 frees, with zero errors and zero live bytes.
Only three inherited descriptors remain at exit. No suppressions apply.
The full native suite also covers partial TLS writes, authentication rejection, idle expiry, cancellation, and repeated restart behavior.

The OpenSSL diagnostic build disables C vectorization for Memcheck's documented vector-scan limitation.
Production retains the optimized provider.
Memory captures use baseline CPU code because Valgrind does not support the native SVE instructions in the initial consumer binary.
These detector accommodations do not support performance claims.

The earlier [resource diagnosis](https://github.com/baskingspot/tls/tree/cc60accc41b8fc134b64a598854bdd5c92d1321c/docs/research/CONSUMER_GATE/20260919-launchpad-resource-cleanup/) preserves real engine and fixture leaks, failing controls, and provider disassembly.
Both early-data abort regressions fail their allocation-count checks before their corresponding fixes.
Candidate CI checks full unit ownership in both Zig versions and all three replay rows on Zig 0.15 (the replay fixture was later found to be stale; see the 2026-12-05 note in `docs/research/PERFORMANCE.md`).
The replay driver depended on Zig 0.15 APIs at the time (since ported). Its cleanup fix changes that benchmark's measurement boundary.
Historical performance captures remain unchanged.

The six [replacement TLS-Anvil captures](https://github.com/baskingspot/tls/tree/cc60accc41b8fc134b64a598854bdd5c92d1321c/docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/captures-8814f1e/) use clean candidate source and Zig 0.15.2.
The manifest binds workflow metadata, raw reports, workflow-log hashes, and provider provenance.
Each provider produces the same role-specific counts:

| Role | Passed | Expected failed | Expected skipped | Not attempted |
|---|---:|---:|---:|---:|
| Client | 92 | 6 | 134 | 205 |
| Server | 105 | 0 | 175 | 157 |

The providers are OpenSSL 3.6.4, AWS-LC 5.5.0, and BoringSSL 0.20260803.0.
Accounted cases are not equivalent to passes.
Expected classifications remain unchanged. No partial-run override applies.
TLS-Anvil does not directly cover RFC 10024 hybrid groups, PSK continuity, or extracted-session ownership.
Those features retain their separate unit and interoperability evidence.

The [b9d03ed consumer capture](../research/CONSUMER_GATE/20260919-launchpad-b9d03ed/) and earlier conformance captures remain historical evidence.
They do not qualify later code.
Operational and memory captures cover only the Linux aarch64 profiles in this table.
z53 does not expose in-process certificate rotation in this profile.

The consumer fixes remain on their qualification PR branches. No live service changed.
No duration-based gate applies.
Delegated independent review did not execute. Parent verification and mutation tests are not independent review.

The #123 contract applies a shared 1–253-octet SNI HostName bound to encoding, length preflight, and parsing.
The parser also rejects an empty ServerNameList. Accepted names remain borrowed, untrusted routing input.
DNS label validation and IDNA conversion remain caller responsibilities.

Six new boundary tests pass. Four initial regressions failed before the fixes.
The additional empty-list mutation fails its expected-error assertion.
Local gates pass for all three providers. Both Zig compatibility lanes pass.

The first #124 slice adds ten tests and ten failing mutation checks.
Both public Finished entrypoints reject trailing messages and non-Finished input with the required alert.
Focused tests also cover disjoint ALPN offers and a missing ServerHello key share.
Five ClientHello duplicate tests exercise the remaining extension types from `client_hello.encode`.

EncryptedExtensions has a standalone fuzz target with empty and populated offer profiles.
A deterministic sweep checks 8,960 single-byte replacements under both profiles.
This is not a coverage-guided campaign. Certificate-chain verification remains unit/differential-tested, not fuzz-driven.
Three more #124 tests cover retained-key capacity and 0.5-RTT sequencing. Four additional mutation checks fail at the intended assertions.
Both roles validate an anchored RSA-8192 certificate, then reject its 1,038-byte public key with `CertificateKeyTooLarge` and `unsupported_certificate`.
The server test stops before CertificateVerify. It does not claim a completed client-authentication exchange.
The 0.5-RTT test constructs coalesced server records before client Finished exists, with independent RFC 8448 application keys.
Both public client paths receive the application data before the peer consumes Finished. The high-level path keeps Finished pending during RX.
These tests qualify the specified API sequences, not every external server implementation.
The #125 [secret-lifetime audit](../slop/security/ZEROIZATION-2026-09.md) confirms residual compiler-generated copies.
Eight compiler/target combinations distinguish erased derived salts from retained return values.
Native disassembly checks direct ECDH outputs and local AEAD-key erasure in both Zig versions.
Lifecycle and failure-path tests have five failing mutation controls.
Both Zig CI recipes and all provider gates pass:

- OpenSSL: 872 passes and one skip.
- AWS-LC: 873 passes.
- BoringSSL: 866 passes and seven skips.

Diagnostic memory gates report zero errors for both compiler versions.
The contract covers designated owned storage, not complete physical erasure of every secret copy.

The #126 hostname contract accepts ASCII DNS references, including caller-converted A-labels.
Callers own IDNA conversion and reference-name syntax checks. The verifier rejects non-ASCII references.
Three focused tests cover A-label comparison and unsupported Unicode input. Two regressions failed before the fix.
Both local CI lanes and all three provider gates pass.

Deferred C ABI work (#30) remains outside these consumers' qualification requirements.

---

## Pillar 1 — Correctness

**All-backend TLS-Anvil proof at `d07c551` (2026-09-17, #108):** Manual runs of
both scheduled workflows used clean `d07c551`. Client runs `35208400497` (OpenSSL),
`35208402638` (AWS-LC), and `35208404759` (BoringSSL) each completed 437 tests:
92 passes, six expected DSA failures, 134 expected skips, 205 not attempted, and
zero unexpected results. Server runs `35208407073` (OpenSSL), `35208409696`
(AWS-LC), and `35208412198` (BoringSSL) each completed 437 tests: 105 passes,
175 expected skips, 157 not attempted, and zero failures or unexpected results.

Commit `d07c551` classifies the 14 observed `NAMED_GROUP`-disabled cases by exact
stable test ID without restoring the broad pattern. It validates packed ML-KEM
coefficients before provider import, maps malformed peer keys to
`illegal_parameter`, and preserves provider faults as `internal_error`. Local
Zig 0.15.2 backend gates pass across OpenSSL, AWS-LC, and BoringSSL; the Zig 0.16
OpenSSL gate also passes. The client and server artifacts record clean
`d07c551` provenance.

**Accepted three-backend captures (2026-09-13 UTC, #91):** OpenSSL
`34739623436`, AWS-LC `34739624161`, and BoringSSL `34739624962` ran at clean
`e5800ee`. Each completed 437/437: 92 passes, six expected DSA failures (#52),
134 expected skips, 205 not attempted, and zero unexpected results. No partial
override was used. Both fixture patches' live jar/class/source digests match
their build stamps. All 3,410 client invocations carry the enabled local-port
diagnostic; none reports a certificate-validity rejection. The raw KeyUpdate
and client-authentication cases strictly succeed on every backend; non-DSA
HappyFlow cases also strictly succeed. An independent evidence review accepted
these captures against #91's criteria. Summaries, provenance, all invocation
logs and all per-test reports are preserved with verified archive manifests in
`docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/captures-e5800ee/`.

The reproduced missing-CA-constraint case, serialization regression, unchanged
issuer validation and narrow #52 classifier, and fresh captures satisfy #91's
acceptance. This restores the bounded correctness/provider conformance claim;
it does not establish a unique retrospective cause for the earlier KeyUpdate
or client-authentication failures, whose original certificate bytes are absent.

**Earlier diagnostic AWS-LC capture (2026-09-13 UTC, #91):** run `34735309314` at clean
`7ae6014` completed 437/437 with matching patched-fixture provenance.
The aggregate reports 92 passes, six expected DSA failures, and zero unexpected results.
Fourteen client invocations reject expired server chains.
All 28 recovered certificates have identical validity endpoints, exactly one second before the client policy and real clocks.
Seven invocations match recorded case ports and adjacent start times.
Those cases report four strict successes and three conceptual successes despite rejection before Finished or CertificateVerify validation.
The green aggregate therefore does not establish the intended negative-test coverage.
The DateTime adapter's copy-to-DER regressions and the accepted captures above
address this fixture defect without relaxing certificate validation.
Historical KeyUpdate and client-authentication failures remain unexplained without their certificate bytes.
Raw logs, case reports, PEM certificates, extraction code, and clock associations:
`docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/captures-7ae6014/`.

**Earlier AWS-LC capture (2026-09-13 UTC, #91):** run `34733530093` at clean
`0f3e3a4` completed 437/437 with matching patched-fixture provenance, 91 passes,
six expected DSA failures, and one unexpected client-authentication failure
(`8446-bejcyb2cLf`). All KeyUpdate tests passed in this run; that does not
establish a fix for their earlier failures. The per-invocation client log
immediately preceding the failed case reports `CertificateExpired` during
server-certificate validation. Actual certificate validity dates have not yet
been captured, so the cause of that rejection remains under investigation.
The new trigger changes startup timing; results cannot establish timing-cause
comparisons with the earlier trigger. Raw summaries, case results, and nearby
invocation logs: `docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/captures-0f3e3a4/`.

**Earlier patched-fixture captures (2026-09-13 UTC, #91):** all three runs at
clean `1d900e2` completed 437/437 without partial-run overrides. OpenSSL
`34728687594` and BoringSSL `34728689625` each have 92 passes, six expected
DSA failures, and zero unexpected results. AWS-LC `34728688542` has 91 passes,
six expected DSA failures, and one unexpected KeyUpdate failure. Each has 134
expected skips and 205 not attempted. Actual jar/class/source hashes match
build provenance. Summaries and metadata are preserved under
`docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/captures-1d900e2/`.
The earlier KeyUpdate failure remains forensically unattributed; current acceptance
uses the fresh captures above, not a claim that this old failure is explained.

**Earlier failed capture (2026-09-12, #91):** scheduled client run
[`34447449765`](https://github.com/baskingspot/tls/actions/runs/34447449765)
on clean `7c5049e` completed 437/437 BoringSSL tests: 92 passed, six
unexpected failures, zero expected failures, 134 expected skips, and 205
not attempted. The six IDs match the historical #52 set, but their raw
`FailureInducingCombinations` include RSA and ECDH_ECDSA roots. The narrow
DSA classifier correctly leaves them unexpected. Client stderr includes
`CertificateIssuerNotCa`; the aggregate log does not establish per-case
causality. No issuer-policy relaxation or broader exception is justified.
The historical clean-capture descriptions below are provenance, not proof
of current correctness. The reproduction and fresh strict-complete captures
required to restore `PROVEN` are recorded above. The same run's AWS-LC summary has
92 passed and six unexpected failures; OpenSSL has 91 passed and seven
unexpected failures. Both also completed 437/437 from clean `7c5049e`, with
zero expected failures, 134 expected skips, and 205 not attempted. Their
per-case causes require separate reproduction.

The #91 investigation also exposed an alert-mapping defect:
`CertificateIssuerNotCa` fell through to `internal_error`. It now maps to
`bad_certificate` (RFC 8446 §6.2), with a regression assertion observed failing
before the fix and passing afterwards. Issuer rejection is unchanged; this
alert correction does not resolve the TLS-Anvil failures.

**Target:** every RFC 8446 MUST is mapped to evidence or an explicit
out-of-scope decision; the things that must *fail* are enumerated and tested as
rigorously as the things that must succeed.

**Supported surface today** (per `CORRECTNESS.md`): TLS 1.3 full handshake over
X25519 and P-256 ECDHE, three mandatory cipher suites, certificate-authenticated
server flight with client verification gates, application data, alerts,
`close_notify`,
post-handshake KeyUpdate (both directions, flood-bounded, record-boundary
enforced). PSK/session resumption is implemented (#110): both roles derive the
resumption_master_secret over the live transcript through client Finished. The
server exposes explicit allocation-free ticket preparation and emission with an
engine-owned unique nonce, caller-supplied fresh random ticket_age_add, a
seven-day lifetime limit, one ticket per record, and a 32-ticket per-connection
server issuance bound. The caller owns opaque identity encoding, persistence,
expiry, rotation, replay policy, resumption-chain limits, and any client-auth
continuity; v1 server-issued tickets do not advertise 0-RTT. The client
surfaces
NewSessionTicket events, produces a caller-storable SessionTicket (identity +
PSK + age/lifetime via ArrayBuffer), and emits a PSK ClientHello
(pre_shared_key + psk_key_exchange_modes + binder over the truncated transcript
prefix). After HelloRetryRequest, ClientHello2 retains a compatible PSK and both
roles recompute/verify its binder over the retry transcript; the server also
enforces PSK identity continuity across the retry (RFC 8446 §4.1.2: ages and
binders may be recomputed and hash-incompatible identities dropped — by lookup
entry or binder length; added, replaced, reordered, or retained-but-dropped
identities rejected; more than 8 offered identities refused before the HRR as a
documented admission bound), from fixed-capacity CH1 fingerprints with no
allocation; the server verifies
binders via a caller-owned PskLookup (which may be called repeatedly per
identity within a handshake) and selects an identity; both sides use the
PSK as the early secret in the key schedule (psk_dhe_ke, PSK + ECDHE). In-memory
tests cover issuance, matching client/server PSKs, resumption, renewal, and
client-auth transcript binding. The repository's OpenSSL-provisioned CI gates
resumption interop in both directions: tls resumes a ticket from openssl
s_server, and openssl s_client resumes a ticket issued by tls. The client and
server state machines handle the PSK resumption flight (EE + Finished, no server
Certificate/CertificateVerify). 0-RTT early data is implemented: the client can
offer early_data + derive the client_early_traffic_secret and send
0-RTT data (sendEarlyData); the server derives the early traffic key from the
selected PSK + ClientHello transcript and decrypts 0-RTT records, enforcing
max_early_data_size. The server emits the early_data extension in
EncryptedExtensions when it accepts 0-RTT (RFC 8446 §4.2.10). The client sends
EndOfEarlyData under the client_early_traffic_secret after the server Finished
and before its own Finished when the server accepted 0-RTT, and does not send
it when the server declined (RFC 8446 §4.5). The server expects and decrypts
the client's EndOfEarlyData with early_rx before the client Finished, and
rejects its absence with unexpected_message. The server declines 0-RTT when
the selected PSK's max_early_data_size is null, omitting early_data from EE;
the client detects this, clears early_tx, and proceeds without EndOfEarlyData.
A server that declines after early records are already in flight now applies
both RFC 8446 §4.2.10 decline strategies (#111). The regular 1-RTT response
trial-deprotects each application_data record with the handshake traffic
key, discards failures up to a configurable wire-byte budget, and treats the
first deprotected record as the start of the client's second flight. The
HelloRetryRequest response skips records with an outer content type of
application_data while ClientHello2 is pending (payloads of one AEAD tag or
less abort with `RecordTooShort` so zero-length abuse cannot burn budget;
ClientHello2 closes the window). The budget is `Config.early_data_skip_limit`
in wire payload bytes (ciphertext + tag, the 5-byte header excluded), default
`frame.max_ciphertext_len` (16640) so one full max-size early-data record
(2^14 + 1 + 16 = 16401) fits; exhaustion aborts with
`EarlyDataSkipLimitExceeded` → bad_record_mac per §5.2. Accepted 0-RTT
records preserve decryption errors (#116): `AuthenticationFailed` maps to
`bad_record_mac`, as §4.2.10 requires. The regression explicitly negotiates
early data, corrupts a record tag, and checks the error and alert.
It failed on the alert assertion before the fix. Authenticated malformed
EndOfEarlyData still produces `UnexpectedMessage` and `unexpected_message`.
Reject-path
tests cover max_early_data_size exceeded, no-PSK-selected early data,
server-declined 0-RTT, and client rejection of server-sent EndOfEarlyData;
decline-skip tests cover ordinary policy decline, no-PSK selection, and
required client authentication declining the PSK on the 1-RTT path, and the
full HRR → skipped early records → ClientHello2 → completed retry handshake,
plus budget exhaustion, malformed/zero-length abuse, skip-window closure,
post-window record corruption, and the default budget covering a full
max-size early record (#111).
0-RTT acceptance is bound to the RFC 8446 §4.2.10 preconditions (#161):
first offered identity, exact ticket/negotiated cipher-suite equality, and
ticket/selected ALPN equality (PskEntry.alpn, both-absent counts as equal);
a failure leaves early_rx null so the trial-decrypt skip path declines the
in-flight records while the PSK may still resume. Regression tests cover
suite mismatch, ALPN mismatch, identity index > 0 (via a two-identity
spliced ClientHello with a recomputed binder), and the matching accept path,
each mutation-checked against the removed gate. Server-side ClientHello
processing is transactional (#160): any error after PSK selection deinits
early_rx and clears the per-ClientHello negotiation state, and
encodeHelloRetryRequest commits its retry_* fields only after every fallible
step succeeds; the regression test fails on the stale-selection assertion
with the errdefer removed.
0-RTT is disabled by default (offer_early_data=false) and the caller is
responsible for replay-safe policy — 0-RTT data is not forward-secret and can
be replayed by a network attacker; no anti-replay cache exists in tls (the
Sans-I/O library cannot own a global replay cache). An in-memory 0-RTT test
proves the early traffic key derivation + EndOfEarlyData + record flow
end-to-end, and OpenSSL 0-RTT interop is CI-gated: a tls client sends 0-RTT
data to openssl s_server and receives the HTTP response.

**Current evidence (real, and good):**

- RFC-cited unit tests; every test names its spec section (AGENTS.md mandate).
- RFC 8448 known-answer vectors for the key schedule and transcript.
- OpenSSL interop in both directions, covered by `zig build test`.
- tlsfuzzer conformance, CI-gated (`just conformance/tlsfuzzer`).
- The TLS-Anvil/tlsfuzzer Zig shims build under Zig 0.16; `just ci`
  (CI-gated via the `test` job in `.github/workflows/ci.yml`) runs the full
  gate (test + lint + examples + conformance) under 0.16, so the external
  conformance harness is not tied to the removed `std.net` APIs. *(#58, #61)*
- TLS-Anvil wrapper/report helper tests are CI-gated under `just conformance/ci`:
  synthetic skip-list normalization, synthetic real-output adapter coverage,
  per-run metadata/provenance capture, and per-run tool-log capture helpers.
  Manual TLS-Anvil runs capture the command and stdout/stderr under the run dir;
  unfinished raw TLS-Anvil reports are rejected by default and partial captures
  are local audit/debug only. A completed server run on `496750d`
  (`conformance/zig-out/anvil/server/20260616-074609`) strict-normalized from a
  clean tree with launch metadata, `Running: false`, `FinishedTests: 437`,
  `TotalTests: 437`, and normalized counts of `passed: 105`, `failed: 0`,
  `expected_skipped: 175`, `unexpected_skipped: 0`, and `not_attempted: 157`.
  `docs/slop/TLS_ANVIL_NOT_ATTEMPTED.md` now accounts for the server and
  client `not_attempted` buckets together: role-mismatched TLS 1.3 rows are
  exercised by the opposite strict capture, including the seven TLS 1.3
  `EncryptedExtensions`/`CertificateVerify`/`Certificate` length-field rows that
  pass in the strict client capture; TLS 1.2/DTLS rows remain explicit
  out-of-scope rows. The attempted
  server-side TLS-Anvil surface is clean
  (`105/105` attempted passed), including `KeyUpdate: passed=4` and
  `ComplianceRequirements: passed=2`.
  The real server suite is wired in `.github/workflows/tls-anvil-server.yml` for
  weekly and manually-triggered runs. A client-mode TLS-Anvil runner and
  `.github/workflows/tls-anvil-client.yml` are wired with the same provenance
  shape. The latest strict-normalized client parent report on `b6aee2c`
  (`ci-28722850517`) is strict-complete (`Running: false`, `FinishedTests: 437`,
  `TotalTests: 437`) with normalized counts of `passed: 91`, `failed: 6`,
  `expected_skipped: 135`, `unexpected_skipped: 0`, and `not_attempted: 205`;
  the workflow conclusion is `failure` because the strict-normalize step
  intentionally exits nonzero while unexpected failures remain. `ComplianceRequirements`
  reports `passed=2`, clearing the #6 `supportsSecp256r1` client row;
  `KeyShare` reports `passed=5` with zero failures; and the previous
  `RecordProtocol.checkMinimumRecordProtocolVersions` AES-256/TCP-fragmentation
  failure no longer appears. `Extensions.sendAdditionalExtension`
  now passes after the #48 unsolicited extension slice. A #4 precursor now
  accepts handshake-time `CertificateRequest` and emits an empty client
  `Certificate` before `Finished` when no client credentials are configured;
  the server can now emit handshake-time `CertificateRequest` for optional or
  required client auth, accept the empty-certificate optional path, and reject
  the required-empty path with `certificate_required` in local tests.
  `ClientAuthentication.clientSendsCertificateAndFinMessage` is now
  `STRICTLY_SUCCEEDED`, and the stale `*ClientAuth*` expected-skip entry has
  been removed. Client-auth emission, server-side verification, and OpenSSL
  interop both directions are now implemented: `ClientHandshake` exposes
  `setCredentials`/`setCertificateChain` (caller-owned chain + signer),
  captures the server-offered CertificateRequest signature schemes, and emits a
  real Certificate chain plus a CertificateVerify signed with the client private
  key over `client_context || transcript_hash` (through Certificate) before
  Finished; the scheme is checked against the server-offered set
  (`SignatureSchemeNotOffered` -> `illegal_parameter`). A client with no
  credentials still sends an empty Certificate, preserving the prior behavior.
  `ServerHandshake` verifies a non-empty client Certificate chain
  (`certificate.parseClientChain` with the server's `client_auth_bundle` or
  `insecure_no_client_chain_anchor` opt-in) and the client CertificateVerify
  against the leaf public key (`certificate.verifyClientSignatureWithSchemes`,
  which also checks the scheme against the server offer), accepting the
  handshake only when Certificate + CertificateVerify + Finished all verify;
  a forged CertificateVerify is rejected with `SignatureVerificationFailed`
  (`decrypt_error`). Application-traffic-secret derivation on the server now
  uses a transcript snapshot through the server Finished (RFC 8446 §7.1) so the
  client Certificate/CertificateVerify absorbed afterwards does not perturb the
  app-secret transcript. In-memory tls client ↔ server required-auth
  integration tests cover the success path and the forged-CV rejection, and
  OpenSSL interop both directions is CI-gated in `src/test/interop.zig`: a tls
  server requiring auth accepts an `openssl s_client -cert -key` peer, and a
  tls client with credentials completes against `openssl s_server -Verify
  -CAfile`. Client-auth leaf EKU/KU enforcement is now live: the
  `LeafUsage.client_auth` path calls `verifyClientAuthWithSignatureSchemes`,
  which checks X.509v3, `KeyUsage.digitalSignature` when KU is present, EKU
  `clientAuth` when EKU is present, and a TLS 1.3-compatible certificate
  signature algorithm — mirroring the server-auth path. A new
  `client_ecdsa_cert_der` fixture with `clientAuth` EKU exercises the success
  path, and policy tests cover EKU-without-clientAuth rejection,
  KeyUsage-without-digitalSignature rejection, and clientAuth-EKU acceptance.
  The offered-scheme rejection of a malicious client CV is covered by a
  dedicated test (verifyClientSignatureWithSchemes rejects a scheme absent
  from the offered list). *(formerly #4 — interop proven; EKU/KU enforcement
  live; malicious-scheme test covers the defensive guard)*
  All six
  remaining unexpected failures align with TLS-Anvil `DSA_WITH_SHA256`
  certificate parameter combinations that tls correctly rejects during server
  Certificate processing; closed #52 classifies those DSA-root TLS-Anvil
  parameter combinations without accepting DSA or hiding non-DSA coverage. The
  `anvil_report.py` normalizer now classifies the six #52 rows as
  `expected_failed` (a visible bucket distinct from `expected_skipped`) when
  per-case `failure_combinations` evidence proves every failed case is a
  DSA-root RSA-leaf (`ROOT=DSA`, `LEAF keyType=RSA`, `keySize` in
  `{1024, 2048, 4096}`) combination; non-DSA cases in the same rows stay
  visible and unrelated failures stay unexpected. The gate is narrow to the
  six exact test ids and requires structured per-case evidence, not broad
  skip-listing. The classifier is covered by synthetic tests, locally replayed
  by re-adapting the raw per-test `_testRun.json` files from the `ci-28722850517`
  artifact, and confirmed by strict client workflow `ci-28725543965` on
  `6ba72b3`: `passed: 91`, `failed: 6`, `expected_failed: 6`,
  `unexpected_skipped: 0`, `not_attempted: 205`, clean tree, and workflow
  conclusion `success`. The `expected_failed` count is the #52 visibility
  mechanism, not a conformance pass. The #48 client-runner scope is now
  strict-clean under that visible #52 classification; remaining external
  conformance breadth is feature-specific — HRR, resumption, 0-RTT, and client
  auth (formerly #1–#4), plus the BoGo re-entry path in #50. Plain P-384 now
  has bidirectional OpenSSL 3.6 interop; the RFC 10024 groups additionally pass
  the pinned upstream tlsfuzzer ML-KEM matrix. A skip-list narrowing during #48
  surfaces the strict-complete f50fcd8
  client capture's `sendEndOfEarlyDataAsServer` STRICTLY_SUCCEEDED row rather
  than the broader `*EarlyData*` skip pattern masking it as `unexpected_pass`;
  server EarlyData disabled rows remain expected-skipped under the 0-RTT
  feature (formerly #3), and this is evidence visibility from #48 rather than
  accepted client execution. BoGo is
  explicitly deferred in
  `docs/research/BOGO_DEFERRED.md` with re-entry criteria tracked by #50.
- **#91 acceptance is satisfied; historical causality has explicit limits.**
  The scheduled client run `34447449765` failed with non-DSA unexpected
  failures on all three backends. A single-case reproduction (HappyFlow
  `8446-jVohiUKi4u`, `ROOT=RSA` leaf RSA-1024 combination) attributes the
  failure to the TLS-Anvil fixture, not tls: the pinned upstream
  `tls-test-framework-1.5.0` `X509CertificateChainProvider` generates chain
  signing (root) certificates without a basicConstraints extension, violating
  RFC 5280 §4.2.1.9; tls's issuer-usage check rejects them with
  `CertificateIssuerNotCa` (observed on the tested backend; the other backends
  are unproven for this path). Upstream v1.5.2 and `main` have the same gap
  (no upstream fix or config option). A minimal in-repo conformance-tools
  patch (`conformance/scripts/anvil-chain-provider-patch/`, wired into the
  conformance build) adds a critical basicConstraints cA=true to the generated
  signing certs only; leaf configs and chain diversity are untouched. Red→green
  is proven for the reproduced case (RSA/ECDH_ECDSA-root HappyFlow cases flip
  from FULLY_FAILED to STRICTLY_SUCCEEDED; the DSA-root #52 class is
  unchanged), the regression is CI-gated (`just anvil-chain-patch-test`),
  provenance digests of the installed jar/class/patch source are recorded in
  client and server run metadata, and evidence (PEMs, probe red/green outputs,
  before/after per-case JSON, client stderr) lives in
  `docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/`. Fresh strict-complete captures
  at `e5800ee` satisfy the all-backend acceptance requirement. The other five
  original non-DSA test IDs were not individually reproduced. A second #91 fixture
  defect is locally reproduced and patched: upstream x509-attacker 4.3.10 has
  no `package-info` for `de.rub.nds.x509attacker.config`, so JAXB marshals the
  config's joda `DateTime` `notBefore`/`notAfter` as empty XML elements and
  `Config.createCopy()`/`ConfigIO` round trips lose the configured
  2026-01-01..2028-01-01 validity window (the copy acquires current dates).
  Upstream report: https://github.com/tls-attacker/X509-Attacker/issues/67.
  The conformance build now injects a package-level
  `DateTimeAdapter` (`DateTimeAdapter.java` + `package-info.java` in
  `conformance/scripts/anvil-chain-provider-patch/`) into the installed
  x509-attacker-4.3.10 jar — atomic per-jar update, pinned-version refusal,
  and a provenance stamp (live jar, adapter class, package-info class, and
  both source digests) recorded and validated in client/server run metadata
  alongside the chain-provider stamp. Regression is CI-gated via `just
  anvil-chain-patch-test` (`ValidityRoundTripProbe`): green against the
  installed jars (repeated `createCopy` + `ConfigIO` round trips, both chain
  certificates, the default 2026–2028 window, non-default windows with
  milliseconds and UTC offsets, deliberately expired/future windows, and actual DER
  decoded by the JDK `CertificateFactory`), red against a pristine
  x509-attacker jar (adapter class absent, dates replaced by "now").
  Evidence: `docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/`
  `validity-probe-green.txt` / `validity-probe-red-pristine.txt`, with commands,
  base revision and artifact/source hashes in `validity-probe-metadata.json`. This is
  local regression evidence; the fresh full captures with both patches are
  preserved in `captures-e5800ee/` and accepted above.
- **TLS-Anvil v1.5.3 transition (#146): upstream adopted the chain fix, the
  local tls-test-framework patch is retired.** Upstream v1.5.3's
  `X509CertificateChainProvider` adds a critical `basicConstraints`
  `cA=true` to every chain signing certificate — the same fix the retired
  fork carried (#91). The fork source, its `apply.sh` patch block, and the
  ttf provenance stamp are removed; the installed
  `tls-test-framework-1.5.3.jar` is byte-identical to upstream. Verified
  at both levels: the config probe passes against the native provider
  (the `includeCA=ENCODE` config check was fork-implementation detail, not
  the invariant — a built signing cert decodes with a critical
  `CA:TRUE` basicConstraints), and the mutation direction stays red: the
  probe fails a pristine v1.5.0-era jar passed as the override. The
  `x509-attacker-4.3.10` DateTimeAdapter patch is unchanged — that jar is
  byte-identical between the two release zips. Run metadata still binds each
  run to the exact installed ttf jar and effective class bytes, without
  patch-stamp semantics. `just conformance/ci` and the full `just ci` gate
  are green under v1.5.3. All v1.5.0 counts and captures in this file are
  that suite's provenance; the v1.5.3 strict-count re-baseline has landed:
  six dispatched workflow runs at `9f8daf2` (client and server, OpenSSL
  3.6.5 / AWS-LC 5.10.0 / BoringSSL 0.20260803.0) strict-normalized with
  `437/437` finished and zero unexpected results, and the counts are
  identical to the v1.5.0 baseline on every role and provider — client
  `92/6/134/205` (passed/expected-failed/expected-skipped/not-attempted)
  and server `105/0/175/157`, with the six client expected-failures all
  the #52 DSA-root class. Evidence:
  `docs/research/TLS_ANVIL_91_CHAIN_FIXTURE/captures-9f8daf2/`. Those suite
  workflows had silently failed on every run since the Zig 0.16 migration —
  Zig 0.16.0's zip-dep fetch cannot write its temp zip under a fresh global
  cache (ziglang #31964) — so no scheduled suite evidence exists for that
  period; the commonHook now mkdirs the cache tmp/ (red→green reproduced
  locally) and the dispatched runs are the first post-0.16 suite evidence.
- Wycheproof boundary vectors at the libcrypto seam.
- Fuzzing on the major parsers plus record decrypt and server `handleRecord`
  pre-auth/post-auth dispatch.
- Internal adversarial security review (Project Glasswing harness: recon → hunt
  → validate) covering the supported parser and state-machine surface. Found
  and fixed three vulnerabilities: an integer-overflow DoS class across 14
  parser bounds-check sites (#72), a server authentication bypass via the PSK
  fast-path (#73), and a selectPsk binders-length overflow. Seven additional
  surfaces verified handled. Recon and findings at
  `docs/slop/security/FINDINGS.md`; the narrow-type arithmetic lesson is
  encoded in `AGENTS.md` and the security agent prompts.
- A follow-up full-source audit (2026-07,
  `docs/slop/security/AUDIT-2026-07.md`) re-read every production file and is
  under active, TDD remediation (one finding-class per slice: failing regression
  test first, then the fix). It surfaced findings the Glasswing pass missed —
  most importantly a CRITICAL server-authentication bypass (S5: an end-entity
  certificate accepted as an issuing CA; no BasicConstraints `cA` / `keyCertSign`
  enforcement on issuers), three further #72-class narrow-arithmetic panic sites
  (S6/S7), a public-AEAD length-mismatch write hazard reachable only off the
  public API / C ABI (S8), plus protocol/state-machine and hardening items
  (S9–S14, H1–H24). This bullet is the current parser/auth-surface status,
  superseding the Glasswing bullet above until remediation completes. Fixed and
  regression-tested:
  - S5 (CRITICAL) — end-entity-as-CA bypass: BasicConstraints `cA` and, when
    KeyUsage is present, `keyCertSign` enforced on every presented-chain issuer
    and the bundle trust anchor. The #118 patch enforces `pathLenConstraint`
    over the selected anchored path. It excludes the target and self-issued
    intermediates from the count. Bundle-anchor constraints apply as local
    policy under RFC 5280 §6.2, consistent with OpenSSL.
    Seventeen new tests cover both public certificate parsers and selected-path
    semantics. The parent reproduced the anchor-constraint mutation failure
    and restored a green core suite: 846 passes, one existing skip.
    All 15 OpenSSL differential checks matched the expected verdicts.
    `just ci`, `just check-backend-boringssl`, and Zig 0.16 `just ci-0_16`
    passed on Linux aarch64. GitHub CI `35482684833` also passed, including
    macOS. The parent reviewed the recovered patch. Delegated independent
    review did not execute. Candidate evidence appears in the section above.
  - S6/S7 — three #72-class narrow-arithmetic panic sites widened to `usize`.
  - S8 — public `Aead.encrypt`/`decrypt` reject mismatched in/out slice lengths
    (`SliceLengthMismatch`) before the backend call; not peer-reachable via the
    RecordLayer (equal-length in-place slices).
  - S9 — after HelloRetryRequest the server validates ClientHello2 against
    ClientHello1 (length-prefixed stable-field digest) and rejects `early_data`
    in CH2 (§4.1.2/§4.2.10). The stable-field digest deliberately excludes the
    `pre_shared_key` identities (ages/binders may be recomputed, §4.1.2), so
    PSK identity continuity is enforced separately from retained CH1 metadata:
    fixed-capacity 128-bit identity fingerprints plus a per-identity removal
    rule the server can prove — drop only identities hash-incompatible with
    the HRR cipher suite, established by the `PskLookup` entry for known PSKs
    or by the offered binder length for unknown ones (§4.2.11.2: binder
    length = the PSK's hash output; an unknown identity whose binder length
    matches the HRR suite's hash claims compatibility and must be retained).
    Added, replaced, reordered, and retained-but-dropped identities are
    `illegal_parameter`. A CH1 that needs a retry but offers more identities
    than the fixed capacity (`max_retry_psk_identities = 8`) is rejected
    before the HRR with `TooManyPskIdentities` (classified `.buffer`, alert
    `handshake_failure`) — an explicit documented admission bound, not a
    claim of support beyond it; with a usable key_share no retention is
    needed and any count is accepted. Regression-tested for #103 with a
    valid-binder identity substitution, addition/reorder/drop rejections,
    permitted-removal/age/binder acceptance, binder-length-based
    unknown-identity rejection, bounded admission, and mutation checks
    (enforcement disabled → substitution/drop tests fail; retention rule
    disabled → compatible-drop case fails; admission disabled → admission
    test fails; binder-length classification disabled either direction →
    the corresponding acceptance/rejection test fails). The #103-review P0
    slack-byte usize-underflow in the new offer iterator and the P1
    pre-existing sibling underflow in `selectPskWithTranscript` are fixed by
    replacing both walks with the vector-bounded `PskOfferIter`
    (client_hello.zig; both readers bounded to their own vectors), with
    wire-level red/green regressions on all three reachable paths (HRR CH1
    capture, CH2 continuity, ordinary PSK selection) that panicked with
    integer overflow before the fix and now return clean decode-class
    errors; the iterator also enforces one-binder-per-identity, which
    tightens previously-accepted malformed offer lists. Local unit evidence
    only (0.15 and 0.16 lanes both green); no external TLS-Anvil/BoGo run
    yet covers these cases. `PskLookup` may now be called repeatedly for the
    same identity within one handshake (CH1 selection, HRR retention, CH2
    selection) — documented on the type; implementations must stay
    side-effect-free.
  - S10 + H1 + H11 — PSK selection honors `psk_key_exchange_modes` (abort on a
    `pre_shared_key` offer with no modes; no resumption without `psk_dhe_ke`) and
    enforces PSK/cipher-suite hash compatibility on both server selection and
    client acceptance; the binder compare is constant-time (§4.2.9/§4.2.11.2).
  - S11 — the client rejects an EncryptedExtensions `early_data` acceptance
    unless it selected the PSK, installed early keys, and no HRR intervened, and
    only offers CH `early_data` when the ticket permits it (§4.2.10/§4.5).
  - S12 + S13 — the client rejects trailing handshake bytes after the server
    Finished, and frames ClientHello2 after HRR as a proper handshake record
    (§4.1.4/§5.1).
  - H6/H7/H8/H10 — X.509 DER strictness: unknown critical extensions rejected,
    SAN dNSName matched only for context-specific GeneralNames, EKU requires a
    SEQUENCE wrapper, and duplicate instances of a processed extension are
    rejected (RFC 5280 §4.2). The #122 patch also rejects unprocessed critical
    extensions and requires a constructed universal SAN SEQUENCE.
    Signed regressions reproduce both original acceptances. Critical-extension
    rejection maps to `unsupported_certificate`, not `internal_error`.
    The local suite passes 849 tests with one skip.
    OpenSSL, AWS-LC, BoringSSL, and Zig 0.16 gates pass.
  - H9 — X.509 time strictness: UTCTime `YY` now follows RFC 5280 (00–49 → 20YY,
    50–99 → 19YY, so a long-expired 19YY cert is no longer read as 20YY),
    GeneralizedTime requires exactly `YYYYMMDDHHMMSSZ`, and impossible dates
    (e.g. Feb 31, Feb 29 on a non-leap year) are rejected.
  - H2/H3 — OpenSSL backend hygiene: EC private scalars are freed with
    `BN_clear_free` (were `BN_free`, leaving secret residue), and `aeadInit`
    rejects a key whose length differs from the cipher's key length before any
    EVP setup (defense-in-depth; unreachable via the typed `Aead` facade).
  - H4/H5 — KEM hardening: the negotiated RFC 10024 group selects an exact
    parameter set and component layout before any provider call. This prevents
    group-echo confusion. The ML-KEM wrapper validates provider outputs against
    the exact ML-KEM-768 or ML-KEM-1024 lengths. ClientHello and ServerHello
    parsers require each group's exact role-specific share length and classical
    point format.
  - Public secret cleanup (#105): `SessionTicket`, `KtlsInfo`, P-256 and P-384
    key pairs, and packed kTLS crypto-info values own `secureZero()` methods.
    Each byte-erasure test failed when its cleanup body became a no-op.
    In-tree callers use those methods instead of raw object-layout erasure.
  - H13/H14 — ServerHandshake record hygiene: `receiveApplicationData` rejects
    application data interleaved inside a pending KeyUpdate fragment, and the
    0-RTT byte counter checks the remaining budget before adding (no saturation
    at `maxInt(u32)`).
  - H18/H19/H24 — misc hardening: `sendEarlyData` now follows the `pending_write`
    interlock (was a write-desync footgun); `parse`/`parseClientChain` validate
    the handshake body-length field like `parseClientCertificate`; and the
    `client_cert_policy` struct default is `.client_auth` (was `.server_auth`, a
    direct-construction trap).
  - H23 — `rejectDuplicateExtensions` caps the extension block at 64 entries
    (outer + inner count guards), bounding the previous O(n²) scan to O(64²) and
    neutralizing the pre-auth CPU amplifier.
  - H21 (partial) — hostname policy: SAN is now required for host matching (CN
    fallback removed, per RFC 9525), and public-suffix wildcards like `*.com` are
    rejected (heuristic, not a full PSL). server.crt was modernized with a SAN
    (key preserved).
  - H12 — the client post-handshake flood counter now tracks KeyUpdate and
    NewSessionTicket separately (limits 16 / 32), both reset on application data,
    so a ticket-heavy server no longer false-trips the KeyUpdate limit. Server
    issuance has its own 32-ticket per-connection bound and emits exactly one
    ticket per record.
    A
    cross-family council endorsed this split and rejected the audit's original
    "don't reset on app data" (which would cap a connection at 16 KeyUpdates for
    life — OpenSSL removed exactly such a cap).
  - S14 — the server now surfaces the verified mTLS client identity: an optional
    caller-owned `Config.client_cert_buffer` retains the verified leaf DER (copied
    only after the client is fully authenticated — after CertificateVerify and
    Finished), exposed via `clientCertificateDer()` / `clientCertificate()`
    (gated on `.connected`, explicit null when no client cert). Ergonomics
    (struct-return shape, three-way absence, parsed subject/SAN helpers) flagged
    for maintainer refinement.
  - H15 (safety subset) — the C ABI no longer silently wedges or ships a silent
    insecure default: a KeyUpdate carrying a response now surfaces as
    `TLS_EVENT_WRITE` (was `.none` + a jammed `err_pending_write`), and the sole
    client initializer is the explicitly-named `tls_client_init_insecure` (was a
    silent `insecure_no_chain_anchor = true`). Full trust-anchor plumbing / a
    verifying `tls_client_init` remain #30.

  Open — the remainder (re-adjudicated 2026-07 by a cross-family council):
  - H16 — `Signer` borrows the `PrivateKey` (deinit-then-use is a UAF). The
    council voted 2-1 to ref-count now, but on code inspection the borrowed
    `Signer` is consistent with tls's caller-owns-everything Sans-I/O design:
    it is a stored caller-owned resource with a documented "must outlive the
    handshake" contract, exactly like caller-owned certs, reassembly buffers,
    keypairs, and ALPN — and the engine never frees it. Ref-counting it (the
    2-1 fix, reasoned from rustls/OpenSSL norms) would make it the lone
    engine-owned backend resource, against the philosophy. Deferred to #30
    (kimi's dissent): cross-language ownership genuinely needs a model at the C
    ABI boundary, where a Zig "must outlive" contract can't be expressed — so the
    credential-lifetime redesign belongs there, as a hard gate before the C ABI
    ships. The Zig API stays borrowed-consistent.
  - H17 — #125 records a [source/disassembly audit](../slop/security/ZEROIZATION-2026-09.md).
    Eight compiler/target combinations retain HKDF return copies outside the erased derived-salt storage.
    Native captures expose ineffective named-wipe attempts and support direct-buffer changes.
    Five mutation controls fail at the intended field or allocation checks.
    Compiler-generated copies and standard-library scratch remain outside the erasure guarantee.
    No secret disclosure or complete physical erasure is asserted.
  - Zeroing responsibility at the caller-owned-buffer boundary is now decided
    and documented rather than accidental (#81). `SliceBuffer.secureZero`
    zeroed the view's own 24-byte header — the fat pointer, its length, and
    `len` — and not the storage it pointed at, so `ClientHandshake.deinit`
    left the retained certificate chain byte-for-byte intact in caller memory
    while reading as though it had cleared it. The two reassembly buffers were
    cleared by nobody at all. Resolved by deleting the method: engines zero the
    secrets they hold inline and never write to memory they were lent, matching
    `RecordBuffer`, which holds decrypted application plaintext over caller
    storage and has never had a `secureZero`. Callers own clearing, stated on
    `useHandshakeBuffer`, `usePeerCertificateBuffer`, and `RecordBuffer.init`,
    and pinned by `deinit leaves caller-owned buffers to the caller` in both
    engines. `integrations/tls-std` discharges the obligation for every buffer
    it declares, gated by `deinit zeroes the wrapper's own buffers, including
    the retained chain`. Note this is a hygiene and honesty fix, not a
    disclosure fix: certificates are public, and the reassembly buffers hold
    whatever handshake plaintext spanned a record boundary.
  - H20 (focused evidence, #124) — coalesced server application data succeeds
    before delivery of client Finished through both public client paths.
    The high-level test receives data while Finished remains pending.
    The low-level test calls `clientFinished` before `receiveRecord`.
    Mutations that block pending-write RX or install the wrong application key fail the receive assertion.
    This evidence rejects the historical blanket interoperability-failure claim. It does not qualify every external server.
  - H21 (contract defined, #126) — DNS-ID verification accepts ASCII reference
    names, including caller-converted A-labels. The caller owns IDNA conversion
    and reference-name syntax checks. Non-ASCII references fail with
    `CertificateHostMismatch`, including under wildcard certificates.
    Three focused tests include two regressions that failed before the fix.
    SHA-1 chain signatures fail policy checks. The separate #75 fix covers
    rfc822Name/URI name constraints.
  - #75 (fixed) — rfc822Name/URI bare-host name-constraint escape: bare-host
    constraints (no leading `.`) now do exact host matching per RFC 5280
    §4.2.1.10, instead of being routed through `dnsNameInSubtree` (subtree
    match). Leading-`.` constraints keep subtree semantics. The differential
    test against OpenSSL 3.6.3 now agrees on every case.
  - #88 (fixed) — externally reported availability vulnerability
    (`p256`/`p384` `KeyPair.generate()` retried a non-retryable backend error
    forever: 100% CPU livelock when the crypto backend cannot allocate —
    reported at gh #88, originally zoxy-io/zoxy#222). Finding 1 (livelock) is
    fixed and regression-tested: the retry is bounded at 4 draws and retries
    only `IdentityElement` (an invalid scalar, range-checked against the
    group order through the backend BN/group APIs before any point math);
    `LibcryptoFailed` propagates on the first occurrence; `KeyPairs.init` is
    fallible at every call site; tls-std maps the local failure to
    `InternalError` with the owned socket closed and `deinit` still a no-op;
    and the retry policy itself is pinned by comptime-draw tests on both
    curves, in which a regressed `catch continue` fails the error/count
    assertions instead of hanging. Finding 2 is fixed: the library-side
    residue is eliminated and regression-tested on all three
    backends — every outermost public fallible backend wrapper (shared EC
    P-256/P-384 key construction and ECDH, X25519, key loading, signature
    sign/verify, key-scheme inference and cert/key pairing checks (#112,
    #113), KEM, and the per-record AEAD seal/open paths) brackets its
    libcrypto calls with `ERR_set_mark`/`ERR_pop_to_mark`, so a handled
    failure removes exactly the queue entries it pushed and preserves the
    caller's, up to the per-thread ring capacity (16 slots, 15 usable —
    beyond that libcrypto itself evicts the oldest entries, including the
    caller's). Backend limitations are documented on the guard:
    DER/PEM key loads cannot preserve pre-existing caller entries on the
    BoringSSL-family backends (their d2i key parsers call `ERR_clear_error`
    between parse fallbacks, destroying the caller's entries and the mark
    before the guard's pop runs; the wrapper still leaves no residue of its
    own there — pinned by a lane-dependent test), the #113 cert/key
    pairing check has the same caveat class on the aws-lc lane (its
    d2i_X509 reaches an unconditional `ERR_clear_error` during SPKI
    conversion on every parse, while BoringSSL clears only on SPKI decode
    failure and OpenSSL does not clear on this path — pinned by the
    lane-dependent #113 hygiene test), and a caller's pending
    `ERR_set_mark` is consumed on those backends even when the wrapper
    pushes nothing (per-entry boolean flag; the caller's entries survive
    until the caller's own later pop). The guard is non-nested by
    construction (the one nesting case, `privateKeyFromP256Scalar` → the
    shared p256 secret-loading impl, is factored into an unguarded impl
    behind two guarded fronts) because the pinned BoringSSL-family err
    sources (aws-lc 5.5.0, boringssl 0.20260803.0) mark with a per-entry
    boolean flag, which nested mark/pop would let the outer pop drain the
    caller's entries; that convention is load-bearing and pinned by a test
    that goes red on the AWS-LC lane under a nesting mutation (OpenSSL's
    counted marks make the same mutation benign there). Queue hygiene is
    proven by facade tests that were red pre-fix on OpenSSL and AWS-LC (OpenSSL
    3.6.4 — the devshell version actually linked for these runs: EC
    residue, caller-preservation, repeated-failures-empty; AWS-LC
    additionally: bad-signature, bad-tag-decrypt, and DER-key-load
    residue) and by mutation checks (guard removal, over-drain to
    `ERR_clear_error`, reintroduced nesting). Allocation behavior is
    asserted by a dedicated standalone executable (`zig build
    errq-alloc-check`, OpenSSL and AWS-LC lanes; wired into `just test`) that
    installs counting `CRYPTO_set_mem_functions` hooks before any libcrypto
    call and, after fully warming the exact failing operation and clearing
    the warmup errors, asserts that each further failing guarded call
    (malformed EC key share, per-record AEAD tag rejection, and the #114
    declined encrypted-PEM load) returns the live-allocation count to the
    baseline snapshot — the
    memory assertion runs before the queue assertion, and with the guards
    removed the executable fails on the memory axis (`AllocationGrowth`),
    as it also does under a deliberate per-call libcrypto-allocated leak in
    `errqExit`. That check remains allocation-count retention evidence, not
    recovery-after-exhaustion: the hooks count and never fail, and
    realloc-based byte growth is invisible to the counts (documented in the
    executable). BoringSSL has no `CRYPTO_set_mem_functions`, so the
    counting-hook check cannot exist there (queue hygiene still applies).

    End-to-end fixed-arena recovery is separately proven against public
    historical zoxy commit `6e13999` (the bounded-keygen revision before
    zoxy v0.2.1 enlarged its 4 MiB heap). Under the original 700-connection,
    5,000 request/s, 15-second trigger dimensions, the same one-CPU zoxy
    configuration with baseline zoxy-io/tls `634567a` recorded 46,204
    crypto-allocation sheds after load and failed all three later TLS probes;
    each probe added another shed. The guarded Zig 0.16 port of this source
    recorded 10,075 sheds, then answered TLS, plaintext, and admin probes after
    cumulative waits of 6, 21, and 51 seconds; its shed count stayed fixed and
    completed TLS handshakes advanced from 676 to 678. A diagnostic one MiB
    A/B also counted allocator-hook null returns directly: the guarded build
    returned null 46,310 times during load and still completed all later TLS
    probes, while the baseline counted 115,749 failures and completed none.
    The one MiB heap and hook counter are diagnostic only, not proposed zoxy
    changes. Current zoxy no longer embeds tls, so the historical revision is
    the closest public reproduction of zoxy-io/zoxy#222. Harness, source
    patches, complete logs, metrics, and checksums:
    `docs/research/ERRQ_88_ARENA_RECOVERY/20260914-zoxy/`.
    The full-cleanup guard is accepted with a measured local record-path cost:
    approximately 18–24 ns on 10 of 12 rows, with two noisier 16 KiB decrypt
    rows at 34–37 ns;
    the smallest AES-GCM rows regress about 19–21%. Minimality of that cost
    is unproven. Raw capture and independently audited corrections:
    `docs/research/perf/20260913-012750-launchpad-errq/` and
    `docs/research/perf/20260913-020140-launchpad-errq-addendum/`.
  - H22 — `entropy.fillLinux` panics on an unexpected `getrandom` errno.
    Decision: keep the fail-stop for the entropy source. For a CSPRNG,
    proceeding without entropy is never acceptable; the only reachable
    errnos are EINTR/EAGAIN (handled) or EFAULT/EINVAL/ENOSYS, which indicate
    a tls or kernel bug, not a recoverable condition. That is consistent
    with BoringSSL/AWS-LC backends, which abort on RAND failure. Backend key
    generation is now separately fallible (#88): `p256`/`p384` `generate()`
    return `p256.Error` — bounded retry of a bad draw, terminal propagation
    of a backend failure — as does `KeyPairs.init`. `KeyPairs.initDeferredP256`
    and `KeyPairs.initDeferred` (server only) move the P-256 derivation, and
    with `initDeferred` the X25519 derivation too, to the ClientHello that
    selects the group (`KeyPairs.deriveFor`, #136): an invalid P-256 scalar
    redraws under `generate()`'s policy, and a backend failure fails that
    handshake as an `AcceptError`. `ClientHandshake.init` panics on a deferred
    keypair in every build mode. Only `x25519.KeyPair.generate()`
    stays infallible (clamping makes an invalid scalar unreachable). The
    fail-stop contract is documented on `entropy.fill` and on the `generate()`
    convenience constructors (x25519/p256/p384), and the `getrandom` abort now
    emits an actionable errno message (`tls: OS CSPRNG getrandom failed with
    errno {d}; cannot generate key material without entropy`) so embedders can
    diagnose the root cause rather than seeing a bare library panic. H12 (post-handshake KeyUpdate counter) is
  deliberately NOT taken as specified: the audit's "don't reset on app data"
  would make the bound a lifetime cap of 16 KeyUpdates and break long-lived
  high-throughput connections; the current reset-on-app-data burst counter
  matches Go's `maxUselessRecords` model. A sound refinement (separate
  NST/KeyUpdate accounting with a research-backed burst limit) is a design call,
  flagged rather than auto-applied.
- Targeted client-side bad-server tests for malformed ServerHello, unexpected
  flight messages, bad CertificateVerify and Finished checks, corrupted
  encrypted records, client-emitted alert descriptions, peer fatal alerts,
  illegal pre-handshake application data, unexpected post-handshake inner content
  types, and truncated-record framing robustness.
- `docs/research/RFC8446_MUST_MATRIX.md` maps TLS 1.3 normative requirements
  to tests, caller-boundary decisions, or explicit out-of-scope feature issues.
  The PSK/resumption (R002-004) and 0-RTT (R002-005) rows remain `PARTIAL`
  because each combines proven engine mechanics with obligations the Sans-I/O
  boundary assigns to the caller: opaque ticket persistence, expiry, rotation,
  replay rejection, and SNI partitioning for resumption, and 0-RTT anti-replay.
  Neither row requires a tls-owned global ticket or replay cache; the engine's
  0-RTT default stays disabled, and the caller supplies the replay policy it
  can actually observe.
- `docs/research/NEGATIVE_SPACE.md` inventories supported-surface malformed and
  malicious peer inputs, mapping each to tls's response and evidence or an
  explicit gap.
- `docs/research/THREAT_MODEL.md` defines the in-scope attacker, defended
  attack classes, non-goals, caller responsibilities, and threat-relevant gaps.
- Explicit verification gates (client must verify Certificate / CertificateVerify
  / Finished before promoting to app keys; server must verify client Finished).
- RFC 5280 name constraints are enforced in the certificate path for DNS, IP,
  rfc822Name, and URI GeneralName forms, including permitted/excluded subtree
  tests, bare-host exact-match for rfc822/URI (§4.2.1.10), critical
  unsupported-subtree rejection, and a differential test corpus against OpenSSL
  3.6.3 covering all four GeneralName forms (#75 resolved).

**Status:** `PROVEN` for immutable candidate `8814f1e` and the recorded profiles.
The #118 and #122 regressions, consumer controls, resource checks, and six replacement conformance captures satisfy the qualification gates.
The #91 fixture regressions and #108 conformance captures retain their historical provenance.

**Evidence and design decisions:**

- **External runner coverage is still partial.** Full TLS-Anvil execution is
  not in PR `just ci`, and BoGo is explicitly deferred per
  `docs/research/BOGO_DEFERRED.md`. The completed strict server/client captures
  account for endpoint-mode `not_attempted` rows, including the `tests.both.*`
  length-field rows that are role-specific despite their package name. TLS-Anvil
  normalization and wrapper-helper tests are gated. The real TLS-Anvil server
  and client suites run in separate scheduled/manual workflows. Historical #91
  runs have strict-clean evidence under the visible #52 `expected_failed`
  classification. The #108 runs of both workflows are strict-clean on all
  three backends at clean `d07c551`. Plain P-384 has bidirectional OpenSSL 3.6
  interoperability on every non-FIPS backend lane. TLS-Anvil has no RFC 10024
  suite, so the three hybrid groups use the same bidirectional OpenSSL matrix
  plus the pinned upstream tlsfuzzer ML-KEM driver: 35 sanity, per-group,
  malformed/truncated/padded-share, point-format, and HRR conversations pass.
  In-memory direct and HRR handshake matrices remain the deterministic core
  regression evidence *(#6)*.
  HelloRetryRequest server retry now passes TLS-Anvil, and client-side HRR consumption for
  supported groups omitted from ClientHello1 `key_share` is implemented with
  RFC-cited unit tests covering the §4.4.1 transcript collapse, ClientHello2
  generation with selected-group-only key_share, rejection when HRR selects an
  already-offered key share, second-HRR rejection, unsupported-group rejection,
  and post-HRR ServerHello cipher-suite/group consistency checks. An in-memory
  end-to-end HRR round trip (tls client → server HRR → ClientHello2 → server
  flight → connected → application-data both ways) is now covered, proving both
  state machines compose with the §4.4.1 transcript collapse. OpenSSL forced-
  HRR interop remains ungated (it needs a client/server config knob to limit
  offered key_share groups so a real peer can be forced to retry; the in-memory
  e2e + TLS-Anvil HRR + unit tests cover the mechanism). *(formerly #1, partial — e2e +
  TLS-Anvil done; OpenSSL forced-HRR interop remains)*. Record-fragmentation
  capability is probe-positive and locally covered for fragmented ClientHello,
  Finished, and KeyUpdate; TLS-Anvil's `RecordLayer.interleaveRecords` remains a
  sender-restriction expected skip, not a missing-fragmentation result. The
  TLS-Anvil-derived failures fixed and closed by completed-run evidence are
  legacy-only `signature_algorithms` rejection *(#35)*, `close_notify` on
  orderly close *(#36)*, compatibility CCS emission *(#37)*, SSLv3
  `legacy_version` rejection *(#38)*, record-fragmentation capability *(#40)*,
  and fragmented KeyUpdate handling *(#41)*.
- **Full TLS-Anvil is scheduled-only, not PR-gated.** The 2-hour runtime
  can't go in PR `just ci`; this is an accepted design decision, not a
  correctness gap. The RFC 8446 MUST matrix is closed for the supported
  surface (unit tests in PR CI), tlsfuzzer is PR-gated (`just conformance/ci`),
  and the full TLS-Anvil server/client suites run in scheduled/manual workflows.
  Historical commits retain strict-clean captures with 437 completed tests.
  The #108 manual runs of both scheduled workflows are strict-clean across all
  three backends at clean `d07c551`. BoGo is explicitly deferred
  (`docs/research/BOGO_DEFERRED.md`).
  The adversarial security review (Glasswing) found and fixed 3 vulnerabilities.
  Future feature work that changes TLS scope must reopen the relevant MUST
  matrix rows in the same change.

---

## Pillar 2 — Ergonomics

**Target:** complete, working, idiomatic client and server examples proving the
Sans-I/O API is pleasant across every I/O model tls claims to support.

**The matrix that defines done:**

| | io_uring | epoll | `std.net.Stream` |
|---|---|---|---|
| Client | `PROVEN` — `examples/iouring_pingpong.zig` runs an io_uring client that completes a full TLS 1.3 handshake and exchanges ping/pong application data with a server thread over loopback; it is Linux-gated and runs in `examples-ci`. | `PROVEN` — `examples/epoll_pingpong.zig` runs a non-blocking epoll client thread that completes a full TLS 1.3 handshake and exchanges ping/pong application data with a server thread over loopback; it is gated in `examples-ci`. | `PROVEN` — the client side of `examples/tcp_loopback.zig` completes a full TLS 1.3 handshake, application-data exchange, and `close_notify` over `std.net.Stream`; it is gated in `examples-ci`. |
| Server | `PROVEN` — `examples/iouring_pingpong.zig` runs an io_uring server thread that accepts a loopback connection, completes a full TLS 1.3 handshake, and responds to ping messages with pong; it is Linux-gated and runs in `examples-ci`. | `PROVEN` — `examples/epoll_pingpong.zig` runs a non-blocking epoll server thread that accepts a single loopback connection, completes a full TLS 1.3 handshake, and responds to ping messages with pong; it is gated in `examples-ci`. | `PROVEN` — the server side of `examples/tcp_loopback.zig` completes a full TLS 1.3 handshake, application-data exchange, and `close_notify` over `std.net.Stream`; it is gated in `examples-ci`. |

**Current evidence:**

- **EstablishedSession extraction (#115, core proven; integration not yet
  wired):** `ServerHandshake.extractEstablished()` hands a connected server's
  post-handshake life to a compact `tls.EstablishedSession` — 736 bytes vs
  the handshake engine's 19,408 on the OpenSSL lane (26x), 1,872 vs 21,120 on
  AWS-LC 5.5.0 and 1,856 vs 21,088 on BoringSSL (inline AEAD contexts;
  >11x), measured Zig 0.15.2 aarch64-linux with a comptime `@sizeOf`
  probe, asserted in a size test — preserving the rx/tx record layers and sequences,
  application traffic secrets, an in-flight KeyUpdate fragment, the
  consecutive-KeyUpdate counter, the last peer alert, an owed KeyUpdate
  response, and the pending-write latch. The connected record paths (record
  classification, KeyUpdate reassembly/ratchet/response, encrypted alerts,
  flood cap, latch) are shared implementations in handshake.zig used by both
  engines — no duplicated engine. Extraction is a move: the handshake engine
  transitions to `.extracted`, never touches the moved backend contexts again,
  and its `deinit` stays safe to call immediately (it wipes only its own
  duplicated secret bytes); it is valid exactly once at `isConnected()`
  (asserted, along with userspace TX, no pending ticket, and no early-data
  layer); both record directions must be userspace — TX ownership is
  asserted, RX ownership is untracked and documented as a caller contract on
  the seam and in `docs/content/_index.md`. Extraction wipes the record-layer bytes
  left behind in the consumed engine immediately (`RecordLayer.
  secureZeroMovedFrom`: no context release, so the moved copies stay live) —
  on AWS-LC and BoringSSL those bytes are the live inline traffic keys, and
  on OpenSSL the key/IV duplicates plus stale context pointers. Tickets must
  be issued before extraction — documented on the seam and in
  `docs/content/_index.md`. Evidence: twelve new RFC-cited tests in
  `ServerHandshake.zig`, including a deterministic differential test that
  drives a kept-connected control engine and an extracted session with the
  same record sequence and requires identical events and byte-identical
  KeyUpdate response records, plus four mutation checks (removing the
  ownership transfer segfaults through the double-freed EVP context on the
  OpenSSL lane; removing the flood-cap reset and removing the obligation
  carry each fail their exact assertions; replacing the moved-from wipe with
  `= undefined` fails the all-zero wipe assertion in BOTH Debug — where
  undefined poison (0xaa) is non-zero — and ReleaseFast, where `= undefined`
  is a no-op and the live keys remain: the discriminating ReleaseFast run is
  recorded, not just the Debug one). The isolated slice's core test gate was green on
  OpenSSL/Zig 0.15.2 Debug and ReleaseFast (803 pass, 1 lane skip each, of
  804), AWS-LC 5.5.0 Debug and ReleaseFast (804 pass each), and BoringSSL
  Debug (797 pass, 7 lane-specific skips), plus the same gate under Zig
  0.16.0: OpenSSL 803 pass/1 skip, AWS-LC 804 pass, BoringSSL 797 pass/7
  skips (`just check-backends-0_16`) — the test gate of each lane, not the
  bench/conformance legs of the full recipes. The
  refAllDeclsRecursive failure that sank the first prototype
  (c4faadc/eceb2fd, reverted in dc8868b/e585ae1) is diagnosed and fixed
  rather than hidden: a pub `= @This()` self-alias is a self-referential
  public declaration, and test.zig's runtime-recursive coverage helper
  follows it without bound (stack overflow); EstablishedSession now follows
  the repo's private-alias convention, and the root export is covered by the
  full refAllDecls walk. After integration with #103, #111, and #114,
  `just ci`, `just check-backend-boringssl`, and `just ci-0_16` passed on
  aarch64-linux: 829 core tests (OpenSSL 828 pass/1 skip, AWS-LC 829 pass,
  BoringSSL 822 pass/7 skips). Zig 0.16 integration validation first caught
  the server footprint ceiling (measured 135,088 bytes; revised ceiling
  135,256, exact buffer deltas unchanged), then a socketpair test closing
  before its peer finished sending. Draining the remaining payload before
  teardown fixed that race; the integration suite passed five additional
  runs. Wrapper/example adoption (tls-std pooling, an example) is deliberately
  not wired in this slice.
- Complete example inventory: `full_handshake.zig`, `handshake_keys.zig`,
  `https_client.zig`, `https_server.zig`, `in_memory_handshake.zig`,
  `iouring_client.zig`, `iouring_pingpong.zig`, `key_schedule.zig`,
  `record_protection.zig`, `tcp_loopback.zig`, and `epoll_pingpong.zig`.
- Every registered example runner built and exited successfully with
  `zig build example-{name} --summary all` on this host, including
  `example-iouring_client`.
- `examples/tcp_loopback.zig` is the strongest ergonomics proof: real TCP
  loopback, tls client + server, full handshake, application data, and clean
  `close_notify` in one command; `just ci` now runs it through `examples-ci`.
- `examples/in_memory_handshake.zig` proves the pure Sans-I/O client/server path
  without sockets, including application data both directions, and `just ci` now
  runs it through `examples-ci`.
- `examples/full_handshake.zig`, `handshake_keys.zig`, `key_schedule.zig`, and
  `record_protection.zig` are educational protocol/crypto demos, not I/O-model
  cells.
- `just ci` runs deterministic TLS smoke examples through `examples-ci`:
  `example-tcp_loopback`, `example-in_memory_handshake`,
  `example-epoll_pingpong`, and `example-iouring_pingpong`, covering the
  `std.Io.net` transport boundary for TCP loopback plus the raw-fd epoll and
  io_uring examples. tls is Zig 0.16-only; the dual-version compat shims and
  Z011 suppressions are gone. *(#58, #61)*
- CI still does not execute manual peer-dependent demos such as `https_client`,
  `https_server`, or `iouring_client`; those demos compile under Zig 0.16 and
  exit non-zero when the peer or io_uring support is unavailable, so they
  cannot be mistaken for proof if wired into a gate later.

**Status:** `PROVEN` for the core Sans-I/O surface. The higher-order
`std.Io.net` wrapper is tracked separately below as `PROVEN`.

**Gaps:** none for the supported adoption path through the core engine.

The caller-owned drive loop around `RecordBuffer`, the explicit `OutBuffer` /
`FlightBuffer` storage, and event-switch dispatch are accepted Sans-I/O trade-offs,
not unfinished core work. `docs/research/DESIGN.md` keeps higher-level wrappers
separate from the engine, and `docs/research/API_ROADMAP.md` puts wrapper proof in
examples or wrapper packages. The #47 design decision rejects a reusable connection
driver in `src/`: blocking, epoll, io_uring, and in-memory flows differ enough that
a shared driver would either own transport I/O or add callback/framework glue. The
reusable core boundary is the handshake types plus `RecordBuffer` and `tls.Outbox`;
CI-gated examples remain canonical for transport drive-loop glue.

### C ABI (#30) — PARTIAL

The C ABI surface for the tls TLS 1.3 client lifecycle is partially
landed. `src/capi.zig` exports C-callable shims (`callconv(.c)`) for the
client lifecycle: `ztls_client_init_insecure`, `ztls_client_deinit`,
`ztls_client_start`, `ztls_client_handle_record`,
`ztls_client_complete_write`, `ztls_client_send_application_data`,
`ztls_client_is_connected`, `ztls_client_selected_alpn`, plus
`ztls_version`, `ztls_client_size`, and `ztls_client_align`. The
opaque-sized approach is used: the C consumer allocates
`ztls_client_size()` bytes with alignment `ztls_client_align()` and
passes the pointer to `ztls_client_init_insecure`; the internal layout is
unstable and not directly accessible. `include/ztls.h` is the C ABI
contract. `zig build -Dcapi` produces `libztls.a` (static) and installs
the header. `examples/c_client.c` compiles against the header + lib
with `zig cc` and runs exit 0. `just capi-ci` is wired into `just ci`.
Zig test blocks in `src/capi.zig` drive a full client handshake (init
→ start → handle_record through connected → send_application_data)
against an in-memory `ServerHandshake` through the C ABI shims.

The security review
(`docs/slop/security/C_ABI_SECURITY_REVIEW.md`) drove the
opaque-sized design: transparent C structs leak secrets and backend
pointers across C struct copies, so the internal state is hidden behind
runtime size/align queries. NULL parameter checks map to
`TLS_ERR_NULL_PARAMETER` before entering the Zig engine. A KeyUpdate carrying a
response surfaces as `TLS_EVENT_WRITE`; NewSessionTicket (and a no-response
KeyUpdate) map to `TLS_EVENT_NONE` without wedging. Certificate verification is
deferred to #30: the sole init is the explicitly-named
`ztls_client_init_insecure` (no server authentication), so an unauthenticated
client cannot be created unknowingly.

**Deferred (tracked under #30):** server-side C ABI shims, RecordBuffer
C ABI, certificate verification, KeyUpdate initiation from C, PSK /
session resumption from C, ALPN offering from C (query is implemented,
offer is not), dynamic linking (`libztls.so` / `libztls.dylib`), and C
conformance harness integration (TLS-Anvil through the C ABI per
`docs/slop/C_ABI_CONFORMANCE.md`). The C ABI is not claimed done.

---

### `std.Io.net` wrapper — tls-std (#77) — PROVEN

`integrations/tls-std/` is the reference higher-order integration: an
opinionated TLS 1.3 stream over Zig 0.16 `std.Io.net`. It is a separate
workspace with its own `build.zig`, `build.zig.zon` (path dep on the core), and
`justfile`; the root delegates through `just integrations-ci`, which is wired
into `just ci` and therefore runs in the `test` CI job.

**Landed and gated.** `Client`/`Server` are the connection types
(`StreamImpl(Hs, role, config)`), with eager `connect`/`accept`, `Io.Reader`/
`Io.Writer` interfaces, `socketHandle`, `hasBuffered`, `info`, and the
`closeWrite`/`abort`/`close`/`deinit` lifecycle, and client authentication
(mTLS) on both roles. `just integrations-ci` runs lint plus 50 tests: 36
fixture-backed socketpair tests, six wrapper-level OpenSSL interoperability
tests, five API tests, two client-example tests, and one smoke test. An API
preflight test rejects invalid hybrid options without creating a socket;
`connect` and `accept` repeat validation before key generation or wire I/O.

**Wrapper interop is CI-gated in both directions, including mTLS.**
`tls_std.Client` negotiates
TLS 1.3, AES-128-GCM, and `http/1.1` with `openssl s_server`, then exchanges an
HTTP request and response through the public Reader/Writer surface.
`openssl s_client` verifies the fixture-backed `tls_std.Server` certificate and
hostname with `-CAfile -verify_return_error -verify_hostname`, negotiates the
same suite and ALPN, exchanges application data, and exits cleanly. Neither test
has a skip path when OpenSSL is absent, and the test run is marked side-effectful
so the build graph cannot substitute a cached non-execution. The same holds for
the two mTLS directions: `tls_std.Client` presents the client fixture
certificate to `openssl s_server -Verify -verifyCAfile -verify_return_error`
(a failed client-cert verification aborts the handshake, so a completed
exchange proves OpenSSL verified the wrapper's credentials), and
`openssl s_client -cert -key` with a generated clientAuth certificate
interoperates with a requiring `tls_std.Server` that verifies against a
caller-owned `Bundle` with the real clock, retains the leaf, and surfaces the
exact generated DER through `info().client_identity`. Negative interop is
also gated: a credential-less wrapper client receives OpenSSL's fatal alert,
and a credential-less `openssl s_client` decrypts the requiring wrapper
server's post-Finished `certificate_required` alert (number 116) while the
server reports `ClientCertificateRejected`.

The following client-authentication properties are gated by socketpair tests
rather than asserted in prose:

- **Client credentials are caller configuration.** An empty
  `client_credentials.cert_chain` is rejected as `InvalidOptions` before any
  wire I/O (the peer sees a bare EOF, and the failure path keeps the
  owned-socket close and deinit-is-a-no-op contract); a signer scheme the
  server's CertificateRequest cannot carry maps to `InvalidOptions` too.
- **Server-side identity retention is exact and bounded.** A requiring server
  with `Config.client_identity_storage` retains the exact client leaf DER
  (`client auth: required insecure mTLS retains the exact client leaf DER`),
  zeroes that storage on teardown, reports a null identity when an optional
  client sends no certificate, and surfaces undersized storage as
  `HandshakeBufferTooShort` rather than `ClientCertificateRejected`
  (`ClientCertificateTooLarge` reclassified `.buffer` in the core `classify`
  table for exactly this reason).
- **Fatal alerts are specific and use the correct key epoch.** The wrapper
  deleted the coarse `errors.alertForClass` (wrapper-only since the
  integrations stopped sharing it) and sends alerts through the canonical
  per-error `tls.alert.alertForError` table — pinned for
  `SignatureVerificationFailed` -> `decrypt_error`, `AuthenticationFailed`
  -> `bad_record_mac`, `MissingTrustAnchor` -> `unknown_ca`,
  `CertificateExpired` -> `certificate_expired`, and silence after
  `PeerAlert` (RFC 8446 §6.2 says do not reply to a peer that already
  aborted). The core advances the server write direction to application keys
  immediately after encrypting its Finished while retaining the client
  handshake read key until the client Finished verifies. A core pair test
  proves a `certificate_required` rejection decrypts only under the client's
  application receive key, and a rollback test proves failed flight encryption
  keeps the handshake write epoch and clears the uncommitted application
  secret (RFC 8446 §4.4.4).

The following correctness properties are gated by tests rather than asserted in prose:

- **Connected streams support split halves.** One reader and one writer can run
  concurrently. RX never owns TX state. One `std.Io.Mutex` serializes each TX
  record through encryption, transport completion, and `completeWrite()`.
  Deterministic gates force a blocked read before the writer starts.
- **KeyUpdate handoff preserves wire order.** RX publishes
  `update_requested` before it waits for TX. The reader, writer, and
  `closeWrite` all drain that request under the TX lease. Peer-side core
  decryption proves that the response precedes application data and
  `close_notify`. It also proves that each record uses the correct key epoch.
- **Incomplete TX is terminal.** A test transport reports seven bytes of
  progress and then `SocketUnconnected`. The first flush reports that exact
  cause. The pending-write latch remains set. Later sends report `TxPoisoned`
  and cannot reuse the sequence number.
- **Abort precedes teardown.** `abort()` shuts down both transport directions
  and wakes blocked reads and writes as `TlsAborted`. A test transport blocks
  after record encryption and wakes only through `netShutdown`. Both tests join
  the active half before `deinit()` clears the connection. `close()` and
  `deinit()` assert that no reader or writer vtable call remains active.
- **The reader honors the whole `Io.Reader` contract.** An earlier revision
  repointed `interface.buffer` at the decrypted record in place — zero copy, and
  legal per the vtable contract — which made the reader's capacity equal to the
  current record's length. `peek(n)` past the record and
  `takeDelimiterInclusive('\n')` (HTTP header parsing) then hit
  `assert(seek == end)` in Debug and silently discarded the unconsumed tail in
  ReleaseFast. `stream` now copies into the destination the generic layer
  supplies; `reader: peek past the current record keeps the unconsumed tail` and
  `reader: takeDelimiterInclusive spans a record boundary` pin the fix, and
  `reader: a line longer than read_buffer reports StreamTooLong` pins the bound.
- **Handshake failures reach the peer.** RFC 8446 §6.2 fatal alerts are sent
  before the socket closes. `connect: hostname mismatch surfaces as
  CertificateVerificationFailed` asserts the tls server peer observes
  `TlsAlertReceived` rather than a truncated connection; manual verification
  against `openssl s_server` shows `SSL alert number 42` (`bad_certificate`).
- **Peer alert detail is observable (#85).** Both handshake engines retain
  the most recent non-close_notify peer alert and expose it via
  `lastPeerAlert()` (RFC 8446 §6.2). Tested per return site (3 client, 4
  server): exact level/description on plaintext, encrypted-handshake, and
  connected paths for both roles; unknown non-exhaustive codes preserved
  verbatim; a later alert replaces an earlier one while close_notify (§6.1)
  and malformed records leave the stored value unchanged; deinit+reinit
  starts null. Mutation-checked red/green (storage removed → detail
  assertions fail with `TestExpectedEqual`). Green under Zig 0.15.2 and
  0.16.0 (`zig build test`). Wrappers (tls-std/tls-xev, C ABI) do not
  propagate the detail; open scope.
- **Error classification is exhaustive by construction.** One `classify` table
  covers the union of every core handshake error set with no `else` arm, so
  adding a core variant is a compile error in the integration until it is
  classified. Two role projections mean the same core error can mean different
  things per role (`UnsupportedCipherSuite` is negotiation for a server,
  `illegal_parameter` for a client). A local keygen failure (#88) is
  deliberately outside that table — it is not a peer event and predates
  in-place init, so `connect`/`accept` map it straight to `InternalError`
  after closing the owned socket and marking the Stream closed, keeping the
  documented `deinit`-is-a-no-op contract on every failure path. That gap is
  what caught PR #89 shipping with `try` on errors absent from
  `ConnectError`/`AcceptError`: the 0.16 lane did not compile.
- **Buffer footprint is configurable and pinned.** `Config` sizes record
  staging, reassembly, read look-ahead, write staging, and optional peer-chain
  retention at comptime. Defaults measure 151_856 bytes (client) and 134_928
  (server); `Config: buffer sizing is the whole story of the Stream footprint`
  asserts each knob's exact `@sizeOf` delta.
- **Post-handshake failures are diagnosable.** The `Io.Reader`/`Io.Writer`
  vtables can only carry `ReadFailed`/`WriteFailed`, which on their own cannot
  distinguish a cancelled task from a forged record from a dead socket. The real
  cause is now recorded before the narrow error is returned and recovered with
  `readError()`/`writeError()`, following the `std.Io.net.Stream.Reader.err`
  convention. Gated by four tests covering `TlsDecryptError` (forged record),
  `TlsAlertReceived` (peer abort), `IdleRecordFlood`, `TlsClosed`,
  `TlsAborted`, and `TxPoisoned`, plus a null-on-healthy-connection case.

**Runs on any `std.Io`, proven not asserted.** zio
(<https://github.com/lalinsky/zio>) is a stackful-coroutine runtime that ships a
full `std.Io` implementation, so tls-std runs on it with zero adapter code:
`rt.io()` goes straight into `Client.connect`. `examples/zio_client.zig` is the
proof and is compiled by `just integrations-ci`; zio is a lazy dependency so
consumers of tls-std do not fetch an I/O runtime. Deliberately **not** a
`tls-zio` package: it would duplicate the drive loop, the reader/writer vtables,
and the error table with `Io` replaced by `Io`, which is the duplicate-artifact
failure mode. `tls-ktls` (#78) still warrants its own package because kTLS is a
kernel offload; it does not implement the interface tls-std targets.

That example also closes the timeout gap by demonstration rather than by API:
the whole exchange races a sleep through `Io.Select`, and a fired deadline arrives
as `error.Canceled` via `readError()`. Measured against `example.com`, both
phases: `handshake cancelled by the deadline` and `transfer cancelled by the
deadline (recovered as error.Canceled)`. Before the `err` convention landed, the
identical experiment reported a bare `ReadFailed`.

### libxev — tls-xev (#76) — REMOVED 2026-11-11

The adapter and its root-package wiring were removed on 2026-11-11. The
maintenance cost did not pay for a second copy of the drive loop, and libxev
never implemented `std.Io`, so nothing else here depended on it. The section
below is the record of what the package did at the revision that removed it;
nothing in it describes the current tree. A caller that needs a completion loop
drives the engine from its own completions, or uses `tls_nonblocking`.

`integrations/tls-xev/` is the completion-driven integration. libxev does not
implement `std.Io` — it borrows `std.Io.net.IpAddress` as a type and nothing else
— so unlike a `std.Io` runtime it needs a real adapter rather than working through
tls-std unchanged. Separate workspace, own `build.zig`/`justfile`; gated by
`just integrations-ci` inside `just ci`.

**Landed and gated.** Both roles. `Conn(role)` is one implementation
parameterised by client/server, exported as `Client` and `Server`: they share the
pump, the wire queue, both I/O paths, and teardown, differing only in which
engine they drive, how the handshake opens, and whether a server flight is owed.
`ClientConfig` (one trust-store load) and `ServerConfig` (one chain and signer)
are both shared across connections. Surface is
`init`/`handshake`/`read`/`write`/`close`/`closeReset`/`deinit` plus `state`,
`selectedAlpn`, and `cipherSuite`.

28 tests cover configuration, connection behavior, credentials, and address
resolution. The client round trip drives a real `xev.Loop` against a blocking
tls server on a thread. Server tests run both roles on one loop over a
socketpair. Configuration tests prove that both constructors reject local
hybrid faults, and that client policy validation precedes trust-store allocation.
The server example uses `openssl s_client` with X25519MLKEM768 and ALPN across
repeated connections on one shared configuration.

The API is not a port of tls-std, and the reasons are structural rather than
stylistic. tls-std's drive loop owns the stack (`while (!isConnected())
blocking_read()`); `Conn.pump` is that loop inverted, with every local promoted to
a field and each completion re-entering it. `Io.Reader`/`Io.Writer` cannot be
offered at all, because `stream()` must produce bytes or fail and has no way to
say "call me back" — so tls-std's drop-in byte-stream seam has no analogue here
and callers get explicit callback operations. `tls.errors.classify` is shared, so
both integrations project from one exhaustive table.

Shape follows a proven server-side libxev TLS integration rather than being
invented: exactly-once callbacks including for synchronous failures, typed `ctx`
with completions hidden inside `Conn`, state-gated operations that *deliver*
`Closed`/`Concurrent` rather than asserting, and caller-owned buffers as runtime
slices so a server can pool them.

`ReadResult` splits `close_notify` from `eof`, which tls-std cannot do
(`std.Io.Reader` has one `EndOfStream` for both). Observed on real traffic:
`www.cloudflare.com` completes with `close_notify` after 1_304_478 bytes across
many records, while a peer that drops mid-request yields `eof` with the
bytes-so-far.

**Both backends validated.** The Linux lane (io_uring) is CI-gated through
`just integrations-ci`. macOS (kqueue) is a recorded manual run: 21/21 on
`Darwin arm64`, 2026-07-25. That run is evidence for kqueue *by name*, not merely
for "a Mac" — `test "libxev backend matches the platform"` asserts
`xev.backend == .kqueue` on Darwin and fails with the actual backend otherwise.

Getting there found a real portability defect that a fully green Linux lane had
hidden. libxev dispatches socket close to a thread pool on the readiness backends
but not on io_uring, so with no pool the close fails `ThreadPoolRequired` and the
fd is never closed — both peers then wait forever. Reproduced on Linux under epoll
(`pool=false: read_cb=false`; `pool=true: read_err=error.EOF`) rather than by
guesswork, and fixed by requiring a pool with an assert at `Conn.init` on the
backends that need one. The lesson is the durable part: io_uring is the permissive
backend, and single-backend coverage is not backend coverage.

**In-flight cancellation (#83):** regression tests cover reads and writes,
abortive and orderly, on io_uring, epoll, and kqueue. tls-xev pins libxev
`7497c85`, the exact head of mitchellh/libxev#224. Its kqueue deletion flush
prevents stale events after `tick(0)`. The macOS lane executes all four variants;
[the acceptance capture](../research/XEV_KQUEUE_83/20260914-production/README.md)
preserves the pin, mutation, test, and probe evidence. The epoll fix works
around what looks like an upstream libxev defect: its epoll TCP watcher
duplicates the fd per operation and the normal completion path closes that
duplicate, but the cancellation path (`stop_completion`) only does
`epoll_ctl(CTL_DEL)` and never closes it. A cancelled read therefore leaks a file
descriptor, and the retained duplicate keeps the socket endpoint alive so the
peer never observes EOF after the original fd closes. `Conn` serializes transport
completions, so the duplicate buys nothing here and is cleared before
registration, with asserts so an upstream change fails loudly. Reported
upstream as mitchellh/libxev#231 (dup leak and endpoint survival),
mitchellh/libxev#230 (the cancel branch testing the cancel's own state instead
of the target's — panic on dead targets, silent deregistration on recycled
fds), and mitchellh/libxev#233 (io_uring cancel matching reused `user_data`).

The write case turned out to be a different defect class than the read case, and
a nastier one. Keeping a write in flight takes a full pipe (`SO_SNDBUF` clamped,
peer never reads), and on a blocking fd io_uring runs that write as a kernel
worker thread blocked in the syscall. Canceling it promptly — the exact shape a
deadline-driven close takes — interrupts the syscall, and libxev's io_uring
write path re-arms on EINTR: the operation resurrects as a zombie that outlives
the close, and its late completion (EPIPE, once the peer finally goes away)
lands on the `Conn` after `deinit` has released it. A use-after-free, found by
the regression test on its first run (bus error at 0xaa, three of three runs).
The retirement that actually works on io_uring is `shutdown(2)`: the blocked
syscall fails promptly with EPIPE and the write's own callback resumes the
close, proven by `probe/stuck_write_cancel.zig` (BrokenPipe on the tick after
the shutdown; cancel of the same stuck write only ever worked when it landed
~25ms late, which is why the earlier probes missed the race). Reads still
retire by cancel on io_uring, and everything on the readiness backends retires
by `epoll_ctl(CTL_DEL)`. The close sequence also gained a `retire_pending`
gate: the socket close waits for the retire op's own completion, so the close
callback — and the caller's `deinit` — can no longer outrun it. That gate is
defense against CQE ordering variance rather than a locally reproducible
sequence; the shutdown retirement itself is mutation-checked (reverting it
fails the write test deterministically). The orderly close with a canceled
write degrades to no `close_notify` by design: the half-sent record has already
desynced the peer's stream and the engine's pending-write latch stays set, so
`sendAlert` refuses and the close proceeds to the socket; a `close_notify`
after half a record would be un-authenticatable garbage.

The former abortive-read failure reached `phase = .released`, but its socket
close callback never fired and `Loop.active` reached zero. Run `34742256947`
reproduces that state at diagnostic revision `f3d0a0e`. The tick-local deletion
was discarded on `wait == 0`. A stale EOF then re-fired and decremented `active`
for an already retired read. The loop gate blocked thread-pool completion
migration. Run `34742815211` passes the same test with only the deletion-flush
hunk. The production pin adopts the reviewed upstream revision that contains
that hunk.

Two hypotheses were tested against real macOS runs and both are dead: libxev
mis-accounting `active` on the cancel path (a single-socket probe comes back
clean on kqueue — `close_cb=true`, `peer=EOF`), and completion lifetime (the
stall is unchanged with `Conn.deinit` disabled in that scenario).

What the two-peer probe found instead is an outright libxev crash on kqueue —
pure libxev, no tls — when one peer cancels an armed read and closes while the
other has a read armed:

    .BADF => unreachable
      src/posix.zig:290 in close
      src/backend/kqueue.zig:1285 in perform   (xev_posix.close(op.fd))
      src/backend/kqueue.zig:960 in thread_perform

The thread-pool worker attempted to close an invalid fd. The earlier closer was
not identified from the failure. With libxev `7497c85`, the same probe reports
both close callbacks, peer EOF, `active=0`, and four spins. This proves that the
pinned revision removes the reproduction. It does not attribute that result to
one of the revision's three kqueue changes. The stuck-write probe originally
hung before cancellation because its socket lacked `O_NONBLOCK`. With the probe
fixed, kqueue reports `Canceled`, the close callback, and `active=0`.

**macOS is now CI-gated.** A `macos-15` job runs `just integrations-ci` on kqueue,
scoped to the 0.16 integrations rather than the whole lane (conformance needs a
Python/TLS-Anvil stack never exercised on macOS). That is the durable fix: five
defects here were invisible under io_uring and every one was found because a
person ran a Mac by hand, so the coverage was only ever as fresh as the last
manual run — the 21/21 that closed #76 was stale within a day.

The macOS runner first narrowed the failure to the abortive read. The isolated
hunk then established the deletion-flush mechanism without a timing change.
Separate mutations remove that hunk and fail each write variant with an integer
overflow. The final production-pin run executes all four tests and passes. No
kqueue cancellation skip remains.



Not gaps, recorded here so they are not mistaken for debt: IOCP/Windows is an
explicit non-goal (`AGENTS.md`: "Target platforms: Linux and macOS. No Windows
support, no portability tax."). Client authentication,
`peek`/`consume`/`writeNegotiationPlaintext` for StartTLS-style detection,
key-update initiation, and session resumption are unrequested tls-xev features
rather than missing work. tls-xev satisfies the supported #76 contract.

---

Client authentication is wrapper-supported and CI-gated (socketpair + both
OpenSSL mTLS directions above). Server-side retention is deliberately leaf-only
(no full client chain).

The supported concurrency boundary is one reader task and one writer task.
Multiple readers or multiple writers share mutable stdlib staging state and are
not supported. `abort()` wakes active halves. The owner joins both halves before
`close()` or `deinit()` clears state.

No wrapper deadline is imposed. `std.Io` cancellation is the mechanism, and
`examples/zio_client.zig` exercises it. Session resumption and 0-RTT wrappers are
outside the #77 contract. `tls-ktls` (#78) and independent distribution (#79)
remain separate expansion work.

---

## Pillar 3 — Performance

**Target:** reproducible benchmarks across a hardware matrix showing tls vs
OpenSSL libssl vs rustls, with a documented methodology that *proves the
comparisons measure equivalent work*. This is the project's justification.

**Current evidence (real, but not yet decisive):**

- `docs/research/PERFORMANCE.md` lays out the intended layers and row-by-row
  equivalence methodology: record protection, parser/framing throughput,
  deterministic client handshake replay, full in-memory tls connection rows,
  OpenSSL EVP raw-AEAD rows, OpenSSL/libssl memory-BIO rows, and rustls
  in-memory client/server rows. It defines which rows are comparable across
  tls/libssl/rustls and which are intentionally tls-only or raw-crypto rows.
  It now includes per-row timed-work inventories for the comparable
  application-data row groups (`AppClientToServer`, `AppServerToClient`,
  `AppPingPong`) and the explicitly non-equivalent `Handshake` row. The
  handshake inventory documents the auth-policy asymmetry: tls performs
  CertificateVerify signature verification, hostname verification, and leaf
  policy checks while rustls's `NoVerifier` does not, and libssl's
  `SSL_VERIFY_NONE` internal CertificateVerify behavior is opaque. `bench-analyze`
  emits `Handshake` in a separate non-equivalent section, not in the comparable
  TLS application-data table.
- `docs/research/perf/EXPLANATION_TEMPLATE.md` provides a per-row writeup
  template with timed-work inventory, raw timing table, normalized perf counter
  summary, hot symbols/disassembly notes, copy/allocation behavior, conclusion, and
  caveats. This is methodology tooling, not committed perf evidence.
- `justfile` has useful local recipes: `bench` for tls rows,
  `bench-capture` / `bench-capture-default` for full-comparison captures,
  `bench-analyze` for `benchstat` comparison of captures,
  `bench-remote-capture` for EC2 provision/deploy/run/pullback/analyze,
  profiling helpers `bench-disasm`, `bench-disasm-libcrypto`, and `bench-perf`,
  row-oriented perf/disassembly tooling `bench-perf-row` and `bench-disasm-row`
  that capture per-implementation, per-row artifacts with stable output paths
  and metadata under `zig-out/perf/<timestamp>/`, and `bench-remote-perf-rows`
  for one-command EC2 row perf/disassembly capture.
  `just ci` no longer runs benchmark measurements; benchmarks are not
  correctness evidence on uncontrolled CI runners.
- `just bench-capture-default` writes a timestamped run directory under
  `zig-out/perf/` with metadata plus tls, EVP, libssl memory-BIO, and rustls
  captures; `just bench-analyze <capture>` compares those captures with
  `benchstat`. Capture metadata records the tls-linked `libcrypto` and the
  OpenSSL EVP/libssl baseline library paths so backend-specific tls captures
  cannot silently poison the baseline rows. The four benchmarks (tls, EVP,
  libssl, rustls) all emit Go-testing-style output and flow through one shared
  `normalize_go` path; the rustls harness auto-calibrates iteration counts to
  `--benchtime` (matching the `benchmark` package's `predictN` loop) and
  disables session tickets (`send_tls13_tickets = 0`, matching libssl's
  `SSL_CTX_set_num_tickets(0)`) so the handshake row measures a clean full
  1-RTT without NewSessionTicket issuance cost. The analyzer splits comparable
  TLS, crypto-floor, and tls-only diagnostic rows and warns when a comparable
  TLS row group has a missing implementation or mismatched sample counts across
  implementations.
- `infra/bench/` is an OpenTofu/NixOS EC2 host recipe with a pinned-ish shape:
  region `us-west-2`, default `c7i.large`, generated ED25519 SSH key,
  public VPC/subnet/security group, Nix flakes enabled, ASLR disabled, a larger
  Nix download buffer for remote cache fetches, and some noisy services masked.
- The AWS README documents the one-command remote path: `just
  bench-remote-capture` initializes OpenTofu, provisions/replaces each requested
  instance type, rsyncs the repo including `.git`, runs the capture inside the
  OpenSSL devshell, pulls the timestamped run directory back, writes
  `benchstat.txt`, and destroys EC2 resources by default unless `--keep-instance`
  is passed. The runner now emits timestamped phase logs and 30-second
  heartbeats during long provisioning/build/benchmark steps. The committed
  default matrix is currently one `c7i.large`; wider matrix runs are selected
  with `--instance-types`.
- `docs/research/perf/20260613-182405-ec2-c7i-large/` is the historical first
  committed EC2 result set. Fresh #11 remote-runner captures now live under
  `docs/research/perf/20260705-183821-ec2-c7i-large/` and
  `docs/research/perf/20260705-194022-ec2-c7i-2xlarge/`, with raw
  tls/EVP/libssl/rustls outputs, `metadata.txt`, and `benchstat.txt`. They were
  captured on clean `c7i.large` and `c7i.2xlarge` hosts in `us-west-2` with
  `--count 5 --benchtime 500ms`; the `c7i.large` capture records git revision
  `5ec2eaae729d7e9aa8746650bf8288327f81fdf1`, and the `c7i.2xlarge` capture
  records git revision `89c869eb2a22c6c0f2ffe077c8f13204a92f4074`.
- The local benchmark docs require metadata: target, CPU model, Zig version,
  optimization mode, and git revision. AGENTS.md separately requires committed
  benchmark numbers to include machine + flags + date.
- `docs/research/PERFORMANCE.md` now carries a **Results and conclusions**
  section stating the performance claim, backed by the n=10 EC2 capture
  (`docs/research/perf/20260712-102422-ec2-c7i-2xlarge/`, formal CIs, p=0.000):
  across the 45 comparable TLS application-data rows on x86_64 `c7i.2xlarge`,
  tls is faster than OpenSSL libssl on every row (+21% to +261%) and faster
  than rustls on all 30 AES-GCM rows (+65% to +131%) and on large ChaCha20
  records; tls is slower than rustls on small ChaCha20 records (16B/128B:
  -50% to -56%), a real measured loss attributed to OpenSSL EVP ChaCha20
  small-record overhead versus ring's direct path. The claim is backed by the
  committed benchstat capture and the row-perf explanations that tie wall-time
  deltas to normalized cycles/instructions/branches and hot-symbol evidence.
  An **Acceptance thresholds and regression gate** section defines the
  repetition policy, the 15% regression threshold on comparable AES-GCM rows,
  and the `just bench-regression-check` recipe (`scripts/bench-regression.sh`)
  that runs a fresh EC2 n=10 capture and compares against the committed
  baseline with benchstat A/B, exiting nonzero on regression beyond threshold.

**Status:** `PROVEN`

Two n=10 EC2 captures — x86_64 (`docs/research/perf/20260712-102422-ec2-c7i-2xlarge/`)
and aarch64 (`docs/research/perf/20260712-201912-ec2-c7g-2xlarge/`) — produce
formal confidence intervals (`± 0%` to `± 5%`) and p=0.000 for every
comparable row. tls beats OpenSSL libssl on every comparable app-data row on
both architectures and rustls on all 30 AES-GCM rows on both architectures;
the ChaCha20 small-record loss to rustls on x86_64 largely disappears on
aarch64 (where OpenSSL's NEON ChaCha20 is more competitive with ring). The
regression gate (`just bench-regression-check`) is committed and tested. The
claim is reproducible and backed by counter/symbol evidence. The canonical
x86_64 capture's rustls.txt is in the pre-Go-bench CSV format;
`bench-analyze.sh` detects this and routes it through a CSV fallback
normalizer, so the committed `benchstat.txt` and a regenerated analysis stay
in sync without re-running the capture.

**Gaps:**

- **Hardware matrix covers both x86_64 and aarch64.** Committed n=10 captures
  on `c7i.2xlarge` (Intel x86_64) and `c7g.2xlarge` (AWS Graviton4 aarch64)
  prove the claim on both architectures with formal CIs. The `c7i.large`
  capture confirms the x86_64 ordering on a smaller shape. Instance-family
  breadth (e.g. AMD, Graviton3) and a final matrix policy remain open for
  marketing-grade evidence, but the core claim (tls faster than libssl and
  rustls on AES-GCM app data on both x86_64 and aarch64) is established with
  formal CIs. macOS (Apple M1 Max) is now proven with an n=10 capture; Intel
  Macs and other Linux distros are not measured.
- **Selected app-data rows and the non-equivalent handshake row now have
  committed perf/disassembly evidence.**
  `docs/research/perf/20260705-215953-ec2-c7i-2xlarge-row-perf/` records pinned
  Linux/x86_64 `perf stat`, `perf report`, `perf annotate`, symbols, and row
  explanations for `AppPingPong/TLS_AES_128_GCM_SHA256/1350` and
  `AppClientToServer/TLS_CHACHA20_POLY1305_SHA256/16` across tls, OpenSSL
  libssl, and rustls. The AES-GCM ping-pong row now has counter evidence that
  tls executes fewer cycles/instructions/branches than libssl and rustls; the
  small ChaCha row now has counter evidence that rustls's ring path is cheaper
  than tls's OpenSSL EVP path. The `Handshake` row has been explicitly demoted
  from comparable output because the auth-policy work differs across harnesses;
  `docs/research/perf/20260706-000535-ec2-c7i-2xlarge-handshake-row-perf/`
  records pinned row-perf evidence showing tls and libssl both perform
  CertificateVerify verification while rustls `NoVerifier` does not. No
  cross-implementation handshake performance claim is allowed from the current
  row.
- **The Zig 0.16/Linux kTLS integration is proven for its documented
  surface.** Core still exports copied traffic-key snapshots and the three
  Linux cipher layouts through `RecordLayer.ktlsInfo()` and `tls.ktls`.
  `RecordBuffer.isEmpty()`, `hasPendingWrite()`, `hasPendingTicket()`, and
  `hasPendingKeyUpdateResponse()` make the one-way activation preconditions
  explicit and prevent application data from overtaking an RFC 8446 §4.6.3
  response. `ClientHandshake.receiveKtlsRecord()` and
  `ServerHandshake.receiveKtlsRecord()` validate kernel-decrypted record
  plaintext while preserving post-handshake counters and RX ratchets;
  `ratchetKtlsTx()` advances an externally sent TX KeyUpdate without producing
  duplicate userspace ciphertext.

  `integrations/tls-ktls` owns the immediate export → pack → `setsockopt`
  sequence and zeroes every local key copy. Activation rejects read-ahead bytes,
  prepared tickets, pending writes, and unanswered KeyUpdate requests, and shuts
  down partial installs. Successful server activation latches TX ownership in
  the engine so later userspace NewSessionTicket emission fails with a typed
  error. Because a userspace buffer cannot exclude ciphertext racing into
  the socket queue, the handoff contract also requires an application-level
  peer barrier; the live suite forces that ordering. The data plane uses
  `sendmsg`/`recvmsg` ancillary metadata (`TLS_SET_RECORD_TYPE` /
  `TLS_GET_RECORD_TYPE`), dispatches AES-128-GCM, AES-256-GCM, and
  ChaCha20-Poly1305, handles peer- and locally initiated live KeyUpdate, sends
  `close_notify` explicitly, and treats bare FIN as truncation. It probes live
  rekey with an identical pre-send TX reinstall rather than trusting the kernel
  version. Kernels without the TLS ULP/cipher skip the live suite; kernels that
  support initial offload but reject a second install expose
  `.unsupported`, reject local updates before sending, and fail closed on a
  peer update.

  The CI-wired loopback suite exercises all three ciphers, userspace-peer and
  both-kTLS-role paths, crossed live rekeys, empty application records,
  proactive rekey after a coalesced NewSessionTicket, exact empty-buffer,
  flushed-ticket, and answered-KeyUpdate activation, two-record helper
  read-ahead drainage,
  explicit close alerts, bare-FIN truncation,
  and bounded fragmented-KeyUpdate failure. It is green locally on Linux
  7.2.3/aarch64 with the `tls` module
  loaded. The package example supersedes the deleted legacy
  `examples/ktls_server.zig` initial-offload proof, which had no control-record
  lifecycle and neither sent nor verified `close_notify` explicitly. The package
  does both.

  Residual scope is explicit in `integrations/tls-ktls/README.md`: one
  single-threaded blocking caller; fragmented KeyUpdate is fatal because the
  kernel pauses before exposing its continuation; pre-live-rekey kernels cannot
  recover from a peer update after RX handoff; affected kernels can stay inside
  `recvmsg` on a stream of empty application records; client session tickets
  are not surfaced after handoff; and kernel-owned records do not yet get RFC
  8446 §5.5 preventive usage-limit accounting. Linux can silently select
  device offload on capable NICs; the package neither detects nor disables it,
  and live-rekey behavior there is driver-dependent and unverified. No
  userspace fallback, splice/sendfile, or unsafe no-padding mode is claimed.
  *(#29, #78)*

---

## Pillar 4 — Providers

**Current conformance evidence (2026-09-13 UTC, #91):** clean `e5800ee`
captures completed 437/437 on all three backends with zero unexpected results,
six expected DSA failures each, verified fixture provenance, and no validity
rejections in the enabled diagnostics. Full evidence is recorded under Pillar 1.
This supersedes the earlier failing aggregate for current acceptance, without
claiming a unique cause for every historical failure. Backend availability and
primitive tests remain separate from end-to-end conformance.

**Target:** aws-lc, BoringSSL, and bring-your-own libcrypto behind a clean seam,
each passing the same correctness and interop gates.

**Current evidence (real, but thin):**

- OpenSSL, AWS-LC, and BoringSSL are selected through `libcrypto.pc` and the
  matching headers. `src/crypto/c_openssl.zig` infers the family from
  `OPENSSL_IS_AWSLC` and `OPENSSL_IS_BORINGSSL`. The absence of both macros
  identifies OpenSSL. No backend environment variable or build option exists.
  `-Dcrypto-fips=true` remains an explicit capability policy for OpenSSL and
  AWS-LC. BoringSSL rejects that option. The flake exposes `.#base`, `.#openssl`,
  `.#aws-lc`, and `.#boringssl` devshells. Each backend shell makes its selected
  `libcrypto.pc` ambient while preserving the OpenSSL CLI for interop tools.
  The AWS-LC and BoringSSL recipes verify their include and library paths in
  Zig's verbose build output. TLS-Anvil workflows assert that selected headers
  match each matrix label before they build conformance harnesses. Benchmark
  scripts make the same assertion before they build tls rows. The BoringSSL
  shell synthesizes `libcrypto.pc` because nixpkgs BoringSSL does not ship one.
  Final local gates passed `just ci`, `just check-backend-boringssl`, and Zig
  0.16 `just ci-0_16` on 2026-09-17. The Zig 0.16 AWS-LC suite passed 766 tests.
  Its BoringSSL suite passed 759 tests and skipped seven capability-specific
  tests. *(#109)*
  AEAD, CertificateVerify signing/verification, certificate public-key
  construction for CertificateVerify, and X25519/P-256 ECDHE dispatch through
  `src/crypto/backend.zig`.
- `src/crypto/backend.zig` exposes a `Backend` enum and an `active` selector.
  The selector combines the inferred family with the explicit FIPS policy.
  The backend owns compile-time capability declarations for
  cipher suites, client/server key-share groups, CertificateVerify schemes, and
  certificate-signature advertisement. `src/x25519.zig` dispatches X25519
  primitives through `src/crypto/backend.zig`; OpenSSL uses EVP_PKEY, while the
  AWS-LC backend uses the flat `openssl/curve25519.h` X25519 API with value
  handles and no EVP_PKEY allocation for X25519.
- `src/aead.zig` is the strongest seam: `RecordLayer` owns TLS nonce/AAD/sequence
  work and calls `Aead.encrypt` / `Aead.decrypt`; the module reuses
  `EVP_CIPHER_CTX` values rather than allocating them per record.
- `src/x25519.zig` (via the dispatch facade) exposes only a hard-coded X25519
  keypair/secret shape to the handshake.
- `src/signature.zig` keeps the caller-facing `Signer` vtable for server
  signing, and its concrete `PrivateKey` helper now routes PEM/DER/scalar key
  loading and signing through `src/crypto/backend.zig`. Scheme inference is
  provider-backed (#112): `PrivateKey.fromPemAuto(pem)` loads the key and
  derives the CertificateVerify scheme from the exact key type
  (`EVP_PKEY_id`, not base_id — RFC 8446 §4.2.3 assigns a loadable
  rsassaPss-OID key to rsa_pss_pss_*, which tls does not implement or
  advertise; a backend may also reject that container while loading) and
  curve via the legacy `EVP_PKEY_get0_EC_KEY` →
  `EC_GROUP_get_curve_name` family, then gates the result against the
  active `certificate_verify_schemes` table, so a key that loads but cannot
  sign CertificateVerify on the linked backend (Ed25519, P-521 today) fails
  at load with `error.UnsupportedKeyScheme` — the capability gate is the
  deliberate deviation from a pure metadata mapping, and it auto-opens if
  Ed25519/P-521 CertificateVerify signing lands later. Load-time cert/key
  pairing is provider-backed too (#113): `PrivateKey.pairsWith(leaf_der)`
  parses exactly one leaf with `d2i_X509` and compares through
  `X509_check_private_key`, returning `error.CertificateKeyMismatch` for a
  parsed-but-unpaired leaf and `error.InvalidCertificate` for invalid DER or
  trailing bytes, so startup and rotation can distinguish a wrong pairing from a
  corrupt file; both inputs are borrowed and the parsed X509 is freed inside
  the wrapper. Both paths run on all three backends (OpenSSL, AWS-LC,
  BoringSSL lanes green), proven by RFC-cited tests for matching and
  mismatched EC/RSA material, both PEM containers, every gate/mapping
  rejection, and CertificateVerify-shaped sign round-trips, with mutation
  checks red on the mapping flip, the gate removal, the pairing comparison
  inversion, and removal of the exact-DER trailing-byte check. Encrypted PEM
  input is declined at load (#114): both loaders pass an explicit
  `pem_password_cb` returning -1 — the provider-family convention for "no
  password available" — so an encrypted key (PKCS#8 PBES2
  `ENCRYPTED PRIVATE KEY`, or the legacy `Proc-Type: 4,ENCRYPTED`/
  `DEK-Info` container) fails with `error.LibcryptoFailed` instead of falling
  back to `PEM_def_callback`, which prompts (on the terminal when one is
  attached, and on stderr either way) and reads process stdin (measured
  pre-fix on OpenSSL 3.6.4 and AWS-LC 5.5.0). Encrypted private keys are not
  part of the loader API and no
  caller-owned password API exists yet; `docs/content/_index.md` states the same. The
  evidence is a source-embedded encrypted pair of fixtures (same RSA key as
  `rsa_pss_key_pem`, both containers), an error-contract test per API, a
  lane-independent error-queue residue test (red under errq-guard removal,
  `TestUnexpectedResult`), an allocation-retention round in
  `errq-alloc-check` (red on the memory axis, `AllocationGrowth`, under the
  same guard removal; OpenSSL and AWS-LC lanes, BoringSSL skips the hook
  check by construction), and a standalone `zig build encrypted-pem-check`
  executable wired into `zig build test` that replaces the loader's
  stdin/stdout/stderr with a two-line passphrase sentinel on a pipe and on a
  PTY and asserts no consumption and no prompt text, bounded by SIGALRM and
  non-blocking probe stdin. Mutation: restoring the pre-#114 NULL callback
  turns that check red on OpenSSL and AWS-LC (`PromptWritten` *and*
  `StdinConsumed`), while BoringSSL was already non-interactive (its
  `PEM_def_callback` returns -1 for NULL userdata, documented in
  `openssl/pem.h`), so the change is behavior-preserving there and makes the
  contract explicit on every lane. Encrypted loads were exercised on all six
  lanes (OpenSSL, AWS-LC, BoringSSL × Zig 0.15.2/0.16); the check's Darwin
  build was verified by cross-target semantic analysis only — linking it
  needs a darwin libcrypto, so it has not been executed on macOS. `PrivateKey` also
  carries a `nonce_mode` option (`NonceMode`, RFC 6979, baskingspot/tls#82):
  default `.random` adds fresh OS entropy under §3.6, and `.deterministic`
  makes an ECDSA CertificateVerify byte-reproducible on every backend (#183).
  ECDSA P-256/P-384 signs in `src/crypto/ecdsa.zig` over std.crypto curve
  arithmetic; libcrypto only parses and stores the key and exports the scalar.
  Non-ECDSA deterministic requests still fail with
  `DeterministicNonceUnsupported`. The RFC 6979 §A.2.5 and §A.2.6 exact DER
  vectors and repeat-signing byte assertions run on all three backends.
  Random and deterministic signatures on both curves also verify through the
  public in-tree CertificateVerify path and libcrypto `ECDSA_verify`. Forcing
  random nonces in deterministic mode turns both exact vectors and both
  repeat-signing assertions red. Removing the curve check turns the
  cross-curve rejection test red with `TestExpectedError`. `just ci` passed,
  followed by a restored-tree `just check` and `just check-backends`. The
  1004-test suite passes on OpenSSL, AWS-LC, and BoringSSL. Normalized `nm -D`
  comparison on OpenSSL moves the test binary from 86 to 84 libcrypto
  relocations. Five provider-param functions leave, `EC_KEY_get0_private_key`
  and `BN_bn2binpad` enter the production scalar export, and `ECDSA_verify` is
  test-only. The production source-level count therefore moves from 81 to 78.
- **Known absent:** the RFC 8446 §4.2.3 `rsa_pss_pss_*` CertificateVerify
  schemes are neither named in `SignatureScheme` nor advertised by any
  backend. Automatic loading therefore rejects rsassaPss-OID keys with
  `error.UnsupportedKeyScheme` when the backend parser accepts the container;
  some backends may reject the container earlier with `error.LibcryptoFailed`.
- `src/certificate.zig` routes CertificateVerify public-key construction and
  signature verification through `src/crypto/backend.zig`; certificate parsing,
  chain signature verification, and path policy remain tls/std-derived code.
  Ed25519 certificate-chain signatures are verified via
  `std.crypto.sign.Ed25519` in `src/certificate_parser.zig` and are advertised
  in the non-FIPS `certificate_signature_schemes` tables of both backends. The
  certificate-chain signature algorithm (RFC 8446 §4.4.2.2) is independent of
  the CertificateVerify scheme (§4.4.3); `certificate_verify_schemes` omits
  `ed25519` because Ed25519 CertificateVerify signing/verification is not yet
  backed by the backend seam.
- `just check-backend-aws-lc` builds, tests, produces the benchmark binary,
  executes a one-row benchmark smoke, runs the in-memory example, builds the
  conformance shims, and runs the TLS 1.3 tlsfuzzer smoke with AWS-LC libcrypto
  linked; the recipe pins `PKG_CONFIG_PATH` to the AWS-LC derivation and checks
  the resolved include and library paths in the combined build log. `zig build
  test` inside `.#openssl` and `.#aws-lc` follows the selected headers.
  `conformance/build.zig` uses the same header inference, so `anvil_client` and
  `tlsfuzzer_server` can be built as AWS-LC-linked harness binaries.
- Handshake SHA-256/SHA-384 (transcript, HMAC, HKDF, Finished, PSK binders)
  run on the backend through `src/crypto/sha2.zig` (#138). HMAC
  (`src/hmac.zig`) and HKDF (`src/hkdf.zig`) are tls code. The handshakes
  key each secret once for the labels derived from it, so one server
  handshake does 14 HMAC keyings and 22 MACs instead of 25 and 25. The keyed
  pad states stay on the stack of one derivation and are wiped in a `defer`.
  Certificate-chain digests in `src/certificate_parser.zig` and comptime
  constants stay on std. Evidence:
  - equivalence tests against std in `src/crypto/backend_primitive_tests.zig`
    (lengths 0..300, large inputs, random update splits, copy-then-continue
    snapshots, HMAC/HKDF) and in `src/hmac.zig` (key and message length
    classes, reuse, split messages)
  - batched expands and batched record layers against independent std
    HKDF-Expand-Label for every label set, in `src/hkdf.zig`
  - the RFC 8448 vectors, and a comptime-versus-runtime pin in `src/hkdf.zig`
  - mutations: a backend update that drops a byte (70 red), a corrupted
    cached outer pad state (64 red), and a MAC that spends the cached inner
    state (74 red, among them every batched test)
  - a size ceiling test for ServerHandshake, EstablishedSession, and the
    suite state on each backend
  These tests pass on OpenSSL, AWS-LC, and BoringSSL. The `-Dcrypto-fips=true`
  identity builds and runs them too. OpenSSL-FIPS caveat: the low-level
  `SHA*_Init` API is libcrypto's default implementation, not the FIPS
  provider. The std code it replaces was also outside the FIPS boundary.
  Performance ([round 1](../research/perf/20260924-launchpad-sha2-138/ANALYSIS.md),
  [round 2](../research/perf/20260924-launchpad-sha2-138-r2/ANALYSIS.md),
  launchpad, AWS-LC 5.5.0), handoff field row `handshake-c64`, cycles per
  handshake:
  - A `-Dcpu=baseline` build needs 0.0-0.4% more than a native build. Before
    #138 it needed 43-45% more.
  - A native build needs 0.5-0.6% fewer than native before #138, on both the
    X25519 and X25519MLKEM768 rows.
  - SHA-384 in-memory handshakes need 18.8% fewer on a native build.
- `src/crypto/backend_primitive_tests.zig` exercises the backend facade
  directly for X25519 (RFC 7748 known vectors plus low-order/all-zero public-key
  rejection), P-256 ECDH (mutual key agreement with fixed scalars, non-04 SEC1
  prefix rejection, and off-curve point rejection), AEAD (round-trip,
  tag-corruption, and ciphertext-corruption rejection for every
  `backend.capabilities.cipher_suites` entry, plus an RFC 8439 ChaCha20-Poly1305
  known-answer vector), and signatures (RSA-PSS SHA-256/SHA-384 plus ECDSA
  P-256/P-384 sign/verify round-trip, tampered-signature rejection,
  `BufferTooShort`, and key/scheme mismatch). These tests run in the normal
  `zig build test` lane and under `just check-backend-aws-lc`, so the same
  primitive vectors pass through both the OpenSSL- and AWS-LC-linked build lanes.
  X25519 and AEAD are backend-divergent in the AWS-LC lane; P-256/P-384 ECDH and
  signature paths still delegate through OpenSSL-compatible wrappers while
  linking AWS-LC libcrypto. This is a per-primitive smoke contract, not a
  Wycheproof matrix or divergent capability proof.
- BoringSSL is a compile + primitive-test + CI-gated lane. `nix develop
  .#boringssl --command zig build test` infers BoringSSL from its headers.
  The suite runs 795 tests: 788 pass and seven capability-specific tests skip
  (measured 2026-09-18, including the #114 encrypted-PEM tests and check).
  BoringSSL has no FIPS policy identity.
  `just check-backend-boringssl` builds, tests, produces the benchmark binary,
  executes a one-row benchmark smoke, runs the in-memory example, builds the
  conformance shims, and runs the TLS 1.3 tlsfuzzer smoke with BoringSSL
  libcrypto linked; the recipe pins `PKG_CONFIG_PATH` to the BoringSSL
  derivation and checks the resolved include and library paths in the build
  log. A CI workflow lane (`.github/workflows/ci.yml` `test-boringssl` job)
  runs `just check-backend-boringssl` under `nix develop .#boringssl` on
  pushes/PRs. Benchmark scripts (`bench-capture.sh`, `bench-perf-row.sh`,
  `bench-disasm-row.sh`, `remote-capture.sh`, `remote-perf-rows.sh`) accept
  `boringssl` as a `--crypto-backend` value; BoringSSL tls benchmark rows
  are tls-linked-only with OpenSSL libssl baselines kept explicit (no mixed
  geomeans). The BoringSSL backend (`src/crypto/backend_boringssl.zig`)
  mirrors the AWS-LC backend: X25519 via flat `curve25519.h`, AEAD via
  `EVP_AEAD` one-shot, EC/RSA/signature via legacy EVP (BoringSSL has no
  provider API), KEM stubs (BoringSSL has `NID_X25519MLKEM768` but no
  `EVP_PKEY_Q_keygen`). The same `backend_primitive_tests.zig` vectors run
  under the BoringSSL lane. The flake synthesizes both `libcrypto.pc` and
  `libssl.pc` for BoringSSL (nixpkgs ships neither) and exports
  `TLS_BORINGSSL_PKG_CONFIG_PATH` / `TLS_BORINGSSL_LIB_DIR` env vars in
  `commonHook`. Zig 0.16 needs BoringSSL warning pragma macros disabled during
  header translation; the translate-c wrapper `openssl_c.h` neuters them and
  they only suppress C warnings (#145). `just check-backends` runs the
  full AWS-LC and BoringSSL suites, while `just ci` runs OpenSSL and that gate.
  TLS-Anvil workflow matrices include `boringssl` alongside
  `openssl` and `aws-lc` for both client and server scheduled/dispatch runs.
  The first BoringSSL TLS-Anvil captures are complete. Server run
  `ci-29157499150` on `fd571eb` is strict-complete `437/437`: `passed=105`,
  `failed=0`, `expected_skipped=175`, `unexpected_skipped=0`,
  `not_attempted=157` — clean, matching the OpenSSL and AWS-LC server
  captures. Client run `ci-29157500023` on `fd571eb` is strict-complete
  `437/437`: `passed=91`, `failed=7` (`expected_failed=6` DSA-root per #52,
  `unexpected_fail=1` KeyUpdate ChaCha20-Poly1305 case), `expected_skipped=134`,
  `unexpected_skipped=0`, `not_attempted=205`. The unexpected KeyUpdate
  failure was `respondsWithValidKeyUpdate` with
  `TLS_CHACHA20_POLY1305_SHA256` + `INCLUDE_CHANGE_CIPHER_SPEC=true`;
  #71 identified the root cause as a `ConnectionRefused` race in the
  `anvil_client`'s `connectToHost` (TLS-Anvil starts the trigger script
  before opening its server socket), not a BoringSSL AEAD or KeyUpdate bug.
  Commit `03e136e` adds a connection retry; local TLS-Anvil verification
  confirms `respondsWithValidKeyUpdate` passes under BoringSSL with the
  fix. CI re-run `ci-29169246626` on `9415920` confirms: `passed=92`,
  `failed=6` (all expected_failed DSA-root #52), `unexpected_fail=0`,
  workflow conclusion `success`.
  BoringSSL benchmark captures are local smoke only (no committed EC2
  row-perf evidence). *(#63, #70, #71 — server capture clean; client
  capture KeyUpdate failure root-caused and fixed, CI-confirmed)*

**Status:** `PROVEN` for immutable candidate `8814f1e`.
Six terminal TLS-Anvil client/server captures cover OpenSSL, AWS-LC, and BoringSSL with zero unexpected results.
The #108 captures remain historical evidence for `d07c551`.

Commit `d07c551` rejects non-canonical ML-KEM encapsulation keys before provider
import. It maps peer input to `illegal_parameter` and keeps provider faults
mapped to `internal_error`. OpenSSL, AWS-LC, and BoringSSL pass the local backend
and tlsfuzzer gates plus the #108 client and server TLS-Anvil runs at their
recorded revision.

Historical baseline: three libcrypto backends compile and pass the full test
suite, tlsfuzzer smoke, in-memory example, and benchmark smoke. The devshells
select matching package paths, and the headers determine the backend family.
All three backends have committed clean
TLS-Anvil captures (437/437 each, no unexpected failures) bound to their
recorded revisions. Older captures do not qualify later code. CI-gated
backend
lanes (`just check-backend-aws-lc`, `just check-backend-boringssl`) run the
same gates as the default. X25519, P-256, AEAD, and CertificateVerify
dispatch through the backend facade; capability tables are backend-owned.

**Design decisions and residual scope:**

- **The provider abstraction is real for handshake primitives; certificate
  chain policy remains tls-owned.** `src/crypto/backend.zig` dispatches
  X25519, P-256/P-384, AEAD, CertificateVerify signing/verification, and pure
  ML-KEM-768/1024 operations. RFC 10024 composition stays in tls above that
  seam. Certificate-chain signature verification and
  path validation stay tls/std-derived rather than backend-backed — that is
  the recorded ownership decision: the backend seam lacks PKCS#1 v1.5 /
  Ed25519 / ECDSA-all-hashes primitives, the std path is exercised and tested,
  and there is no FIPS/perf driver to move it. On divergent-backend evidence,
  FIPS-narrowed capability tables (`openssl-fips`, `aws-lc-fips` backend
  identities) provide a comptime divergence matrix — each FIPS table drops
  ChaCha20-Poly1305, RSA PKCS#1 v1.5 certificate signatures, Ed25519, and
  ML-KEM, with comptime `assertSubset` checks proving FIPS ⊆ non-FIPS and seven
  divergence tests under the default backend verifying the excluded algorithms
  are missing — and the AWS-LC EC/RSA/signature path is recorded as a
  compatibility-justified keep-compatible decision (no OpenSSL 3.x provider
  API in AWS-LC 5.0.0 headers). Honest residual: capability-layer evidence is
  the floor; external-runner FIPS conformance lane and full Wycheproof JSON-
  harness breadth are still absent. BoringSSL backend now compiles and passes
  primitive tests with a CI-gated lane and tlsfuzzer smoke (#63 CI/follow-up
  slice); the BoringSSL TLS-Anvil server capture is clean (105/105, matching
  OpenSSL/AWS-LC) and the client capture has 1 unexpected KeyUpdate/ChaCha20
  finding (#71, root-caused and fixed locally — ConnectionRefused race in
  anvil_client). *(#60, #63, #70, #71)*
- **aws-lc has a real test lane but not a full external conformance matrix.**
  The AWS-LC package path links AWS-LC libcrypto and runs the unit suite.
  X25519 uses AWS-LC's flat `curve25519.h` API, while AEAD uses AWS-LC's
  BoringSSL-style `EVP_AEAD` one-shot API, and ML-KEM uses its pure KEM API.
  P-256/P-384 ECDH and signature
  paths delegate to OpenSSL-compatible wrappers using the legacy
  `EC_KEY_*` / `EVP_DigestSign*` API — the only API AWS-LC 5.0.0 exposes for
  these primitives (see the compatibility-decision gap below). CI-gated
  strict-complete TLS-Anvil
  AWS-LC captures on `ca53590` completed cleanly for both endpoints: server run
  `28746130104` had `437/437` finished, `passed=105`, `failed=0`,
  `expected_failed=0`, `expected_skipped=175`, `unexpected_skipped=0`,
  `not_attempted=157`; client run `28746130840` had `437/437` finished,
  `passed=91`, `failed=6`, `expected_failed=6`, `expected_skipped=135`,
  `unexpected_skipped=0`, `not_attempted=205`. The local AWS-LC provider-lane
  benchmark capture `docs/research/perf/20260705-160550-awslc-local/` records
  selected TLS handshake and 1350-byte ping-pong rows with tls linked against
  AWS-LC and OpenSSL libssl baselines linked against OpenSSL; it is measurement
  evidence, not a performance conclusion or Linux x86_64 perf/disassembly proof.
  Wycheproof coverage is now facade-direct for X25519, all advertised AEAD
  suites, P-256/P-384 ECDH (known-answer shared secrets), RSA-PSS SHA-256
  (verify + tamper tcId 62), ECDSA P-256/P-384 (verify + invalid-DER tamper)
  under both the OpenSSL and AWS-LC lanes — inline comptime hex with tcId and
  source-JSON citations, no JSON harness. Provider/FIPS/version capability
  proof: FIPS-narrowed capability tables (`openssl-fips`, `aws-lc-fips`)
  declare that ChaCha20-Poly1305, RSA PKCS#1 v1.5 certificate signatures,
  Ed25519, and ML-KEM are dropped, with comptime `assertSubset` checks
  proving each FIPS table is a strict subset of its non-FIPS counterpart and
  seven divergence tests under the default backend verifying the excluded
  algorithms are missing. Honest residual: Wycheproof vectors are facade-
  direct and JSON-harnessless (selected tcIds, not full Wycheproof breadth),
  and there is no external-runner FIPS conformance lane for a FIPS-linked
  libcrypto build. *(#60)*
- **OpenSSL-compatible EC/RSA/signature path for AWS-LC is a compatibility
  decision, not a speed placeholder.**
  X25519 and AEAD have AWS-LC-specific primitive paths. EC (P-256/P-384) key
  construction, ECDH, and signatures (RSA-PSS/ECDSA sign+verify) delegate to the
  OpenSSL-compatible implementation in `backend_openssl.zig`, which uses the
  legacy `EC_KEY_*` / `EVP_PKEY_assign_*` / `d2i_*` / `EVP_DigestSign*` API
  family. An API survey of AWS-LC 5.0.0 headers (Nix `aws-lc.dev`,
  `nixpkgs#aws-lc.dev`, include path `…/aws-lc-5.0.0-dev/include/openssl/`)
  confirms AWS-LC does not expose the OpenSSL 3.x provider API at all:
  `EVP_PKEY_fromdata`, `OSSL_PARAM`, `OSSL_PROVIDER`, `OSSL_DECODER`, and
  `EVP_PKEY_CTX_new_from_name` are absent from `openssl/evp.h`, `openssl/ec_key.h`,
  and all other headers; `provider.h`, `core.h`, and `param_build.h` do not exist.
  The legacy `EC_KEY_*` / `EVP_PKEY_assign_*` / `d2i_*` / `EVP_DigestSign*` API
  is the only key-construction/signature path AWS-LC provides, so there is no
  alternative API to measure against — a measurement with nothing to compare
  against is not informative. The translate-c wrapper (`openssl_c.h`)
  already conditionally excludes `core.h`, `core_names.h`, and `params.h`
  from the AWS-LC translation (#145). The
  `backend_aws_lc.zig` header doc cites this as a compatibility decision (#60
  slice C). A prior scratch measurement on OpenSSL 3.6.2 showed the legacy
  EC/RSA construction path is faster than naive `EVP_PKEY_fromdata`/decoder
  replacements on that backend, reinforcing that the legacy path is not a
  compromise — but the AWS-LC decision rests on the API survey (no alternative
  exists), not on a speed claim. *(#60, slice C done — compatibility-justified,
  no AWS-LC alternative API to measure)*
- **Capability gating covers the whole advertised handshake surface.**
  ClientHello cipher suites, named groups, `signature_algorithms`, and
  `signature_algorithms_cert` come from the active backend capability table.
  Server selection consults the same facade. Public `tls.capabilities` exposes
  `active_backend`, `is_fips`, `hybrid_groups`, group support, policy validation,
  and the P-384 requirement. OpenSSL, AWS-LC, and BoringSSL advertise all three
  RFC 10024 groups. The `openssl-fips` and `aws-lc-fips` identities advertise
  none. Explicit local policy returns `InvalidHybridPolicy`,
  `HybridGroupUnavailable`, or `MissingP384KeyPair` without a downgrade.
  Those FIPS tables also drop ChaCha20-Poly1305, RSA PKCS#1 v1.5 certificate
  signatures, and Ed25519. They retain AES-GCM, P-256/P-384, X25519, RSA-PSS,
  and ECDSA. Comptime subset assertions and divergence tests enforce the
  reduced set. The FIPS build option declares compile-time policy only.
  The caller or linker must ensure that libcrypto runs in FIPS mode.
  The strict-complete `b6aee2c` client TLS-Anvil capture (`ci-28722850517`)
  closes the remote P-256 evidence gap with `ComplianceRequirements: passed=2`
  and `KeyShare: passed=5`. *(#6, #60)*
- **Named-group/key-exchange plumbing is group-sized and provider-backed.**
  X25519, P-256, and opt-in P-384 ECDHE work on both roles. RFC 10024 adds
  X25519MLKEM768, SecP256r1MLKEM768, and SecP384r1MLKEM1024 through pure
  ML-KEM provider operations with tls-owned component order and secret
  composition. Exact ClientHello/ServerHello share lengths, malformed point
  rejection, direct negotiation, HRR selected-group-only ClientHello2,
  transcript collapse, and direct plus post-HRR PSK resumption with application
  data are covered locally. Bidirectional OpenSSL 3.6 interop exercises plain P-384 and
  every hybrid group with tls linked to each non-FIPS backend. TLS-Anvil has no
  RFC 10024 coverage; the pinned upstream tlsfuzzer ML-KEM driver instead covers
  35 external conversations across the three groups, including HRR and malformed
  share rejection. Large KEM union variants use pointer captures to avoid Zig
  0.15's x86_64
  by-value offset bug *(#6, #65)*.
- **The facade contract is partly enforced by primitive tests, not a full
  matrix.** `src/crypto/backend_primitive_tests.zig` runs the same X25519,
  P-256/P-384 ECDH, AEAD, and all currently advertised CertificateVerify
  signature primitive vectors through the backend facade under both the OpenSSL
  and AWS-LC lanes in `zig build test` and `just check-backend-aws-lc`;
  BoringSSL has its matching backend lane. ML-KEM-768 and ML-KEM-1024
  keygen/encapsulate/decapsulate round trips and all three RFC 10024 handshakes
  run in those same lanes. The suite also includes selected facade-direct
  Wycheproof vectors for X25519 and all
  advertised AEAD suites, while the
  wrapper-level Wycheproof tests still cover the public `x25519`/`aead` paths.
  This is a narrow primitive/vector contract — it is not yet a full Wycheproof
  JSON-harness breadth, a per-primitive divergent-cipher/per-primitive
  divergent-signature evidence matrix, or an external-runner FIPS
  conformance lane. Wycheproof is now facade-direct for X25519, AEAD,
  P-256/P-384 ECDH, RSA-PSS, and ECDSA P-256/P-384 (selected tcIds, both
  OpenSSL and AWS-LC lanes); the FIPS divergence matrix is comptime (subset
  asserts + divergence tests under the default backend); the certificate-
  chain ownership decision is recorded as keep tls/std (see the cert-chain
  ownership gap above). BoringSSL backend now compiles and passes primitive
  tests with a CI-gated lane, `just check-backend-boringssl` recipe,
  benchmark lane, and tlsfuzzer smoke (#63 CI/follow-up slice); the
  BoringSSL TLS-Anvil server capture is clean (105/105, matching
  OpenSSL/AWS-LC) and the client capture has 1 unexpected
  KeyUpdate/ChaCha20 finding (#71, root-caused and fixed — ConnectionRefused
  race in anvil_client). *(#60, #63, #70, #71)*

---

## Pillar 5 — Marketing flair

**Target:** the "why tls over libssl" story, told clearly and backed by Pillar 3
numbers.

**Status:** `PROVEN`

**Current evidence:** `README.md` leads with the proven performance story —
real n=10 numbers on x86_64 and aarch64, the honest ChaCha20 small-record
loss stated alongside the wins, mechanism tied to cycles/symbols. The README
also carries the honest security posture (adversarially reviewed, 3 vulns
fixed, not an external audit). The "why tls over libssl" narrative is the
README's Performance + Why-it-works-this-way sections; the benchmarks-as-
marketing surface is the README headline table + `docs/research/PERFORMANCE.md`
full tables. The herald agent's voice-calibration notes are committed in
`.pi/agents/herald.md`.

The story is told, backed by `PROVEN` Pillar 3 numbers, on the front door.
A standalone why-tls page, a separate benchmarks page, or a project site
would be additional surfaces but are not required for the target ("the story,
told clearly and backed by numbers").

---

## Pillar 6 — User docs

**Target:** external adoption from getting-started → API reference → integration
guides, without reading source.

**Current evidence:** `README.md` gives a root on-ramp and fresh-project module
wiring pointer. The root fetched package exposes `tls` and the
`tls_std`, `tls_nonblocking`, and Linux-only `tls_ktls` integration modules, all
Zig 0.16 and 0.17. The distribution consumer compiles from an isolated package
cache and rejects eager benchmark, test-runner, or fixture-decoder fetches on
core and standard-wrapper paths. `docs/content/_index.md` documents the
caller-owned-buffer model, `RecordBuffer`, `Outbox`, the `pending_write` /
`completeWrite()` interlock,
server credential flow (`setCredentials` plus `sendServerFlightBuffered`), ALPN
error behavior, supported-surface boundaries, fresh-project dependency wiring,
an API reference for the exported handshake/buffer/signing/key-exchange types,
runtime
integration notes for blocking streams, in-memory transport, epoll, and io_uring,
and the CI-gated adoption examples (`in_memory_handshake`, `tcp_loopback`,
`epoll_pingpong`, and `iouring_pingpong`).

**Status:** `PROVEN`

**Gaps:** none for the supported adoption path. Documentation for future
features belongs with the owning feature issues before those features enter the
supported surface.

---

## Immediate cleanup actions (entropy brakes)

These are not feature work; they stop the bleeding and make the rest legible.

1. **DONE — reconcile the five duplicate todo pairs.** Completed via the
   GitHub-issue migration; HelloRetryRequest, PSK/resumption, 0-RTT policy,
   client cert auth, and extension negotiation are now tracked by #1–#5.
2. **DONE — decide the canonical-ID policy and repoint citations.** Committed
   files now cite the canonical GitHub issues (#1–#5), not duplicate pi todos.
3. **DONE — Consolidate `docs/research/`.** The reconciliation kill-list that
   lived in #20 was applied; #20 is open again for recurrent readiness drift.
   Status assertions moved here, and `docs/research/*` keeps mechanism,
   rationale, acceptance criteria, and runbook mechanics.
4. **DONE — Define workspace ownership for build.zig / just recipes.**
   `src/build/` modules and root `just/` sub-files exist, while domain
   subprojects such as `conformance/` own their local workflows and root
   delegates to them. Benchmark recipes separate tls development runs from full
   comparison captures, OpenSSL interop runs as normal Zig tests instead of
   standalone build-step binaries, and `tests/fixtures/` is the only real
   fixture source tree.
5. **DONE — Unify the conformance façade.** `just conformance/<recipe>` delegates
   to the conformance subproject, and TLS-Anvil/tlsfuzzer normalized result
   formats are CI-tested under `just conformance/ci`.

The PSK review found that a SHA-384 PSK is bound to one hash and is never
selected by a default server, which prefers TLS_AES_128_GCM_SHA256 and then
skips the hash-mismatched entry before falling back to certificates. The
SHA-384 end-to-end test configures `supportSuites(&.{.aes_256_gcm_sha384})`;
removing that call makes the test fail on `selected_psk == null`, which is the
evidence that the suite requirement is real rather than documentation theatre.
The same review confirmed the HRR deferral cannot launder a bad binder: a
tampered ClientHello1 that draws an HRR, followed by an honest ClientHello2,
fails with `InvalidPskBinder`.
