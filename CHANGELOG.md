# Changelog

All notable changes to tls are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `tls.warmCrypto()` moves provider RNG setup ahead of the first handshake without a direct dependency on `crypto` (#285).
- `peerLeafDer()` exposes the verified peer leaf DER on both handshake cores and record adapters. `handshake_core.Client.usePeerCertificateBuffer` supplies caller-owned retention (#281).
- `exportKeyingMaterial()` implements RFC 8446 §7.5 and RFC 9266 on both handshake cores, record adapters, and compact sessions. It includes SHA-256 and SHA-384 vectors, lifecycle and input bounds, and hashed contexts of any length (#281).
- `Certificate.Parsed.singleUriSan`, `Certificate.validateWorkloadUri`, and `Certificate.matchWorkloadUriPrefix` provide zero-allocation workload identity checks. `certificate.Policy.verify_leaf` applies caller policy during certificate verification (#281).
- `tls_nonblocking.SocketClient.Options.credentials` answers a server's client certificate request with the caller's chain and signer (#282).

### Changed

- **Breaking:** the `handshake_core.Server` client-auth setters return `error{UnexpectedMessage}!void`. Add `try`. A server can choose client authentication from the negotiated ALPN, after `provideClientHello` and before `sendFlight`. A policy other than `.none` is refused once the ClientHello selected a PSK, and `admitEarlyData` refuses configured client authentication (#281).
- Application epochs retain the exporter secret, adding 48 bytes on aarch64 and 64 bytes to native x86_64 compact sessions. The caller leaf-policy pointer adds 16 bytes to handshake layouts (#281).

## [0.13.0] - 2026-12-28

### Added

- `certificate.IdentityPolicy.leaf_fingerprint` authenticates self-signed peers without a CA bundle through `ClientHandshake.Config.certificate_identity` and `ServerHandshake.ServerConfig.client_certificate_identity`.
- `peerCertificateFingerprint()` and `clientCertificateFingerprint()` expose the authenticated leaf's SHA-256 digest after a certificate handshake and null after PSK authentication.
- `tls_std.Verify`/`ClientTrust` and `tls_nonblocking.Client.Options`/`SocketClient.Options` expose the same policy and preserve fingerprints after extraction.

## [0.12.0] - 2026-12-26

### Added

- Client post-handshake reassembly for a `NewSessionTicket` or `KeyUpdate` split across records: `ClientHandshake.Config.reassembly`, `EstablishedClientSession.bindPostHandshakeStorage`, `tls_nonblocking.Buffers.reassembly` (default empty), or `tls_std.Config.post_handshake_reassembly_storage` (default null). `ClientHandshake.extractEstablished()` clears the session's buffer instead of borrowing worker scratch; callers bind persistent storage explicitly.
- A native differential X.509 chain fuzz target builds in the separate `test-native-oracle` binary (`-Dnative-oracle`) while the main native library and test binary stay libcrypto-free; `just fuzz-native-oracle` and the fuzz workflow run it.
- A current native-vs-OpenSSL AEAD capture at `346a8cd` in `docs/research/perf/20261225-214140-launchpad-aead-backends/`.
- The TLS-Anvil client suite derives P-521 leaf certificate chains when the client offers `ECDSA_SHA512`; the framework patch is documented in `conformance/scripts/anvil-chain-provider-patch/NOTICE.md`.

### Changed

- Dependencies: `stdx` v0.11.0 and `crypto` v0.1.1.

## [0.11.1] - 2026-12-25

### Changed

- The default `native` backend is documented as production-supported. Its CI
  coverage now includes an aarch64 Linux lane, native TLS-Anvil client and
  server workflows, stateful-handshake and name-constraints/SAN fuzz targets,
  and x86_64 P-521 Memcheck where Valgrind can translate fastp.

### Fixed

- The approved-only test build uses the build's leading group in the
  `encodeRetry` extra-extensions test, so `just check-approved-builds` passes
  under OpenSSL and AWS-LC.
- `release.yml` now requires a completed green CI run for the release commit
  before creating a tag or release, so a red commit cannot be published.

## [0.11.0] - 2026-12-25

### Added

- `tls.traffic_secrets.KeyLog`, `KeyLogLabel`, `max_keylog_line_len`, and
  `formatKeyLogLine` format TLS 1.3 and QUIC traffic secrets into NSS
  `SSLKEYLOGFILE` lines without coupling the core engine to filesystem I/O.
  `tls_nonblocking.Client.Options.key_log` exports handshake and application
  secrets as each level completes (including on mid-handshake failures), wipes
  retained scratch secrets at establish, failure, or teardown, and wipes the
  key-log callback's temporary secret references after each flush.
- `tls_nonblocking.anchors.addSystemCerts` and `loadSystem` take explicit
  `SystemOptions` (`cert_file`, `cert_dir`) and load host OS trust stores without
  `std.Io` on Linux and macOS; the loader never reads environment variables, so
  callers handle `SSL_CERT_FILE` and `SSL_CERT_DIR` themselves (and `cert_dir`
  is one directory, not a colon-separated list). Well-formed certificates tls
  does not support are skipped and counted, malformed DER fails the load,
  FIFO/device/directory entries are skipped without blocking, and
  `addCertsFromPemBytesCounted`/`loadSystemCounted` report added and skipped
  counts. macOS loads `/etc/ssl/cert.pem`; `tls_std.trust_store.loadSystem`
  remains a separate loader that ignores those variables and reads the macOS
  keychain.
- ECDSA P-521/SHA-512 CertificateVerify signing and verification, certificate
  chain verification, and private-key loading are enabled where the compiled
  fastp engine backs P-521 (#237). P-521 tests are skipped under Linux arm64
  Memcheck via `scripts/check-memory.sh --skip=P-521` because Valgrind cannot
  translate the fastp NEON engine.
- `RecordLayer.keyUpdateDue()`, `ClientHandshake.txKeyUpdateDue()`,
  `ServerHandshake.txKeyUpdateDue()`, `EstablishedSession.txKeyUpdateDue()`,
  `EstablishedClientSession.txKeyUpdateDue()`, and the `tls_std` engine
  delegates expose the RFC 8446 §5.5 AEAD usage-limit threshold; `tls_std` and
  `tls_nonblocking` act on it automatically.

### Changed

- CertificateVerify and certificate-chain ECDSA P-256/SHA-256 and P-384/SHA-384
  verification routes through the active crypto backend (`p256_nistz`/`fastp`
  on native, `EVP_DigestVerify` on OpenSSL, AWS-LC, and BoringSSL). Other ECDSA
  hash pairings and Ed25519 remain on `std.crypto`.
- **Breaking:** `x25519.KeyPair.generate()` returns `Error!KeyPair` instead of
  hiding a fallible backend call behind `catch unreachable`; callers handle
  `error.LibcryptoFailed` and `error.IdentityElement`.
- The pinned `baskingspot/crypto` dependency is v0.1.0 (with `stdx` v0.10.0),
  passing `pkey` handles by pointer and compiling vendored `fastp`/`fastpq` C and
  assembly on supported targets (`fastp` also on libcrypto builds for P-521
  signing). Native ML-DSA signing can reach about 170 KiB of stack (`fastp` up
  to 56 KiB; reserve 192 KiB), lazy curve initialisation is a spin wait that is
  not fork-safe, affected Intel cores require process-wide speculative store
  bypass disablement, and the fastp work pool's `page_allocator` fallback means
  not every primitive buffer is caller-owned.

### Fixed

- A connected client control record (`NewSessionTicket`, `KeyUpdate`, or alert)
  commits only RX-owned fields and `clientSendKeyUpdate` commits only TX-owned
  fields, so a `tls_std` client with concurrent reader and writer no longer
  rewinds `tx.seq` or reuses an AEAD nonce; `tls_std` also answers a peer
  `KeyUpdate` or automatic usage-limit rekey under the TX lease instead of
  poisoning a racing writer with `PendingKeyUpdateResponse`. A fatal `tls_std`
  read error latches, sends the mapped alert on a best-effort basis (skipping it
  when the TX mutex is busy), and refuses later reads and writes.
- The AES-GCM AEAD usage limit applies only to TX application data: at `2^24`
  records `sendApplicationData` and `sendPreparedApplicationData` return
  `error.KeyUpdateRequired`, while `KeyUpdate` and alert records remain sendable;
  RX enforces only the `u64` sequence wrap. `tls_std` and `tls_nonblocking`
  send `KeyUpdate(update_not_requested)` automatically one record before the
  limit, and `tls_nonblocking.write` returns `WouldBlock` without accepting
  plaintext at the threshold.
- Key-exchange ephemeral private keys and early secrets are wiped when
  ServerHello commits and in `extractEstablished()`; native ML-KEM private seeds
  are wiped from the phase-union tail; staged handshake copies, `HandshakeSecrets`
  temporaries, and named secret locals in C init are securely zeroed. The
  server keeps its accepted 0-RTT early traffic secret until EndOfEarlyData so
  in-flight early records still decrypt.
- Strict parsing and state-machine conformance: ClientHello, ServerHello, and
  CertificateVerify reject trailing bytes; the certificate-list parsers require
  exact lengths; a ServerHello selecting an advertised group with no client key
  share returns `IllegalParameter`; a PSK-authenticated server may not send
  CertificateRequest or Certificate; the core server propagates ClientHello
  parse errors instead of collapsing them to `UnexpectedMessage`; and
  `extra_extensions` survive into PSK ClientHello1 and ClientHello2.
- `deriveSessionTicket` stores the full configured reference identity
  (`policy.host_name`), including address literals that send no SNI, and
  resumption binds offers to that identity.
- A client with a negotiated RFC 8449 `record_size_limit` splits its second
  flight (Certificate, CertificateVerify, Finished) across records instead of
  failing with `PlaintextTooLarge`. The OpenSSL `record_size_limit` interop test
  asserts the negotiated state rather than claiming OpenSSL honors the offer;
  client post-handshake reassembly remains unimplemented.
- Certificate and chain-policy fixes: non-canonical certificate envelopes and
  trailing bytes are rejected; optional `issuerUniqueID`/`subjectUniqueID` fields
  no longer hide KeyUsage, EKU, SAN, or critical extensions; RSASSA-PSS SPKI
  leaves are rejected with `CertificateSignatureAlgorithmUnsupported`; the
  signature-algorithm policy exempts only actual self-signed anchors, not a
  self-issued intermediate, and insecure-anchor mode exempts a verified
  self-signed top certificate; IPv4-mapped IPv6 SANs match IPv4 name
  constraints, while an IPv4 SAN matches an ordinary IPv6 subtree only inside
  `::ffff:0:0/96`; and ECDSA chain verification rejects non-minimal DER on the
  `std` fallback for every curve/hash pairing.
- Trust-anchor lookup scans every bundle certificate, checks anchor `notBefore`
  and `notAfter` against the verification time, tries each same-subject
  candidate so duplicate-subject roots both anchor chains, and lets a lower
  valid anchor match when a bundle candidate is expired or not yet valid. The
  shared anchor decoder installs ML-DSA and RSASSA-PSS-signed roots from tls's
  parsed subject and validity instead of std's parser.
- `tls_nonblocking.Server` acquires an overflow slot only once the small RX ring
  is full, so a 5-byte pre-auth header no longer pins a shared slot, and EOF
  while waiting for the oversized body latches as `UnexpectedEof`; a peer that
  fills the ring can still hold a slot until record completion or teardown, so
  callers must enforce a per-connection deadline.
- C ABI: `baskingspot_tls_version()` returns the package version instead of
  `"0.1.0"`; `baskingspot_tls_client_handle_record` initializes the
  event on every return including zero-length-record rejection; and the header
  documents the minimum output buffer, that `BASKINGSPOT_TLS_ERR_BUFFER_TOO_SHORT`
  from `handle_record` is not retryable, and the insecure-initializer warning.
- ServerHello parsing accepts `pre_shared_key` in any extension position
  (RFC 8446 §4.2.11). Resumed handshakes against servers that send it before
  `key_share` and `supported_versions` no longer fail with
  `error.IllegalParameter`.

## [0.10.0] - 2026-12-16

### Added

- `SessionTicket.encodedLen()`, `SessionTicket.encode()`,
  `SessionTicket.decode()`, and the zero-copy `SessionTicket.View` with
  `SessionTicket.decodeView()`, `isExpired()`, `matchesServerName()`, and
  `toTicket()`. A typical ticket packs into ~161 bytes instead of the
  1,096-byte fixed struct (worst case `SessionTicket.max_encoded_len` is
  1,094), and `ClientHandshake.PskStart.resumption_view` resumes directly
  from a decoded view without materializing the struct (#272).
- `ClientHandshake.extractEstablished()` returns the compact
  `tls.EstablishedClientSession` for a connected client (#271): both
  application traffic secrets, the resumption master secret, negotiated group,
  post-handshake flood counters, alerts, and the TX latch, with the same
  KeyUpdate, `NewSessionTicket`/`deriveSessionTicket(nst, server_name, alpn)`,
  alert, and alert-rollback behavior as the handshake engine. On aarch64-linux,
  `EstablishedClientSession` is 224 bytes on OpenSSL, 1,376 on AWS-LC, and
  1,152 on native. The handshake engine's moved-from record layers and suite
  are wiped and `deinit()` no longer frees them.
- `tls_std.ClientOptions.advertised_groups` and `key_share_groups`: forward
  group-offer and key-share pinning to `ClientHandshake.Config` and validate
  both in `ClientOptions.validate()`, so a `tls_std` client can emit a
  post-quantum-only ClientHello with no classical fallback.
- `tls_std.ClientOptions.record_size_limit` and
  `tls_std.ServerOptions.record_size_limit`: forward RFC 8449 limits (64..16385
  bytes) to the handshake and reject out-of-range values during validation
  (`tls_std.ServerOptions.ValidationError` gains `InvalidRecordSizeLimit`,
  while the client propagates `RecordSizeLimitTooSmall` /
  `RecordSizeLimitTooLarge` through `ClientOptions.ValidationError`) (#273).
- `sendPreparedApplicationData()` encrypts application plaintext already
  staged in `out[header_len..]` in place under the current TX key, uniformly on
  `EstablishedSession`, `EstablishedClientSession`, the `tls_std`
  `ServerEngine`/`ClientEngine` delegates, and the existing handshake engines
  (#273).

### Changed

- **Breaking:** `server_hello.KeyShare` and `client_hello.Parsed` borrow key
  share bytes from the parsed message instead of copying them, so both values
  are valid only while the input message buffer lives.
  `server_hello.KeyShare` classical variants are `*const [32]u8`,
  `*const [65]u8`, and `*const [97]u8`, and `kem.data` is `[]const u8`;
  `client_hello.Parsed` `public_key`, `public_key_p256`, and `public_key_p384`
  are optional borrowed pointers (`?*const [32]u8`, `?*const [65]u8`,
  `?*const [97]u8`). `server_hello.parseWithSessionIdEcho` now returns
  `ServerHello` by value instead of taking an out-parameter. On aarch64-linux,
  `server_hello.ServerHello` drops 1,678 -> 40 bytes,
  `server_hello.KeyShare` 1,672 -> 32 bytes, and `client_hello.Parsed`
  496 -> 320 bytes (#272).
- `tls_std.Client` and `tls_std.Server` streams no longer embed a duplicate
  16 KiB TX staging buffer. `writer()` buffers directly in the connection's
  single wire-record buffer up to the negotiated RFC 8449 outbound fragment and
  encrypts it in place via `sendPreparedApplicationData`; reader-side
  `KeyUpdate` responses, `close_notify`, and alerts use a separate 27-byte
  `control_out` buffer so concurrent reads never touch staged TX plaintext.
  `Config.write_buffer` now caps the `Writer` buffer slice instead of adding
  storage, and a full record write no longer performs a second 16 KiB copy. On
  aarch64-linux, cumulative since v0.9.0, a default `tls_std.Client` drops from
  153,592 to 66,800 bytes on OpenSSL (223,776 to 67,744 native) and a default
  `tls_std.Server` from 83,768 to 66,768 (85,248 to 67,712 native) (#273).
- **Breaking:** `ClientHandshake.policy` is removed; callers that read or set
  it must use `ClientHandshake.core.policy`, the single `certificate.Policy`,
  and `processFlight(payload, policy)` still overrides it per flight.
  `certificate.verifyCertificateVerify` now takes `?signature.OfferedSchemes`
  (the 2-byte mask `handshake_core.Client` retains) instead of a
  `SignatureScheme` slice. The handshake suite state is a tagged handshake /
  application epoch union, the server keeps no parsed peer-share array
  (`handshake_core.PeerShare` is removed), and
  `handshake_core.peer_share_storage_len` grows by 17 bytes for a
  self-describing entry header; direct `handshake_core.Server` callers using
  `usePeerShareStorage` must size that buffer with the new length. On
  aarch64-linux, `Suite` shrinks from 616 to 472 bytes on OpenSSL and AWS-LC,
  608 to 464 on BoringSSL, and 656 to 512 on native; cumulative since v0.9.0,
  `ServerHandshake` is 2,080 bytes on OpenSSL, 3,808 on AWS-LC, and 3,536 on
  native (was 21,248 / 22,952 / 23,440), and `ClientHandshake` is 1,768 on
  OpenSSL, 3,496 on AWS-LC, and 3,360 on native (was 5,144 / 6,848 / 75,328)
  (#274).
- **Breaking:** `ClientHandshake` and `ServerHandshake` no longer embed a
  2,594-byte leaf public key in their phase union. Certificate-authenticated
  callers supply `ClientHandshake.Config.leaf_key_storage` or
  `ServerHandshake.Config.leaf_key_storage` (or
  `StorageBinding.leaf_key_storage` through `bindStorage`) with at least
  `ClientHandshake.leaf_key_storage_len` /
  `ServerHandshake.leaf_key_storage_len` bytes; both alias
  `handshake_core.leaf_key_storage_len`, which is 2,592 bytes.
  `ServerHandshake.Config.leaf_key_storage` is required only when
  `ServerConfig.client_auth != .none`; a server with `client_auth == .none` and
  a PSK-only client need no leaf key storage. Direct `handshake_core.Client` /
  `handshake_core.Server` callers call `useLeafKeyStorage(storage)` with at
  least `handshake_core.leaf_key_storage_len` bytes. The `tls_nonblocking` and
  `tls_std` scratch types supply leaf storage automatically:
  `tls_nonblocking.Server.HandshakeScratch`,
  `tls_nonblocking.Client.HandshakeScratch`, `tls_std.HandshakeScratch`, and
  `tls_std.ClientHandshakeScratch`; `tls_nonblocking.Server.init()` and
  `tls_nonblocking.Client.init()` require `Config.leaf_key_storage == null`
  alongside `Config.reassembly == null`. Client ephemeral KEM keys now live
  only in the pre-ServerHello phases,
  `handshake_core.Client.deinitStandaloneKemKeys()` is removed, and KEM
  keypairs no longer duplicate their parameter set (`mlkem.KeyHandle` holds
  only the backend key, and `mlkem.publicKey` / `mlkem.decapsulate` take the
  `ParameterSet` explicitly) (#269).
- **Breaking:** `tls_nonblocking.Client.init()` now takes a
  `*Client.HandshakeScratch` (holding the `ClientHandshake`, its 64 KiB
  reassembly buffer, and the 2,592-byte leaf key storage) and requires
  `Config.reassembly == null` and `Config.leaf_key_storage == null`; the
  scratch supplies both. At `handshake_complete` the client extracts
  `EstablishedClientSession` and releases the scratch.
  `tls_nonblocking.SocketClient.init()` keeps that scratch on its stack and
  releases it before returning. `tls_nonblocking.Client.Options.alpn` is
  borrowed for the connection's life because `selectedAlpn()` and
  `deriveSessionTicket()` reference the chosen entry. On aarch64-linux,
  cumulative since v0.9.0, the finished `tls_nonblocking.Client` drops from
  5,256 to 368 bytes on OpenSSL,
  6,960 to 1,520 on AWS-LC, and 75,440 to 1,296 on native;
  `tls_nonblocking.SocketClient` drops from 104,352 to 33,936 bytes on OpenSSL,
  106,064 to 35,088 on AWS-LC, and 174,544 to 34,864 on native (#271).
- **Breaking:** `tls_std.Client.connect()` now takes a worker `*Client.Scratch`
  (`tls_std.ClientHandshakeScratch`) and extracts `EstablishedClientSession` on
  return, releasing the scratch. `tls_std.ClientOptions.alpn` is now borrowed
  for the connection's life because `selectedAlpn()` and `info()` reference the
  chosen entry; keep the `alpn` slice and its names alive until the connection
  is done (#271).
- **Breaking:** `ClientHandshake.selectedAlpnProtocol()` returns the matching
  slice from `ClientHandshake.Config.alpn_protocols` instead of copying it into
  an inline 256-byte buffer, so `Config.alpn_protocols` and its entries must
  outlive connected use, as `ServerHandshake.Config.alpn_protocols` already
  required. `ClientHandshake.State` gains `.extracted` after
  `extractEstablished()` consumes the engine; update exhaustive switches over
  `ClientHandshake.State` (#271).
- The client connected record path lives in `handshake.zig` and is shared by
  `ClientHandshake` and `EstablishedClientSession`. `ClientHandshake.handleRecord`
  keeps at most one staged engine copy on the stack — the nested
  `processFlight` and `clientFinished` staging copies are gone (#271).
- **Breaking:** `EstablishedSession.suite` changes from the handshake `Suite`
  to `suite_state.AppSecrets` (only the two application traffic secrets), and
  its `rx` and `tx` fields change from bidirectional `RecordLayer` to
  `RecordLayer.Rx` and `RecordLayer.Tx`; `EstablishedSession.suite` no longer
  exposes handshake transcript or resumption state. On aarch64-linux the
  session drops from 808 to 176 bytes on OpenSSL, 1,944 to 1,328 on AWS-LC,
  and 2,272 to 1,104 on native (#275).
- **Breaking:** `RecordLayer` is split into directional `RecordLayer.Tx`
  (encrypt context) and `RecordLayer.Rx` (decrypt context).
  `ServerHandshake.rx`, `.tx`, and `.early_rx` change from `RecordLayer` /
  `?RecordLayer` to `RecordLayer.Rx` / `RecordLayer.Tx` / `?RecordLayer.Rx`,
  and `ClientHandshake.rx`, `.tx`, and `.early_tx` change to `RecordLayer.Rx` /
  `RecordLayer.Tx` / `?RecordLayer.Tx`. `RecordLayer.key_limit` and
  `aead.Context.suite` are removed; `RecordLayer.Tx` and `RecordLayer.Rx` keep
  `suite: CipherSuite`, expose no raw `aead` field, and have no `clone()`
  method. `RecordLayer.init`,
  `RecordLayer.initLimited`, `Aead.suite()`, and `aead.Context.init()` take
  `*const Aead` instead of copying traffic keys by value, and
  `Aead.keyUsageLimit()` is now the free function `aead.keyUsageLimit(suite)`.
  `RecordLayer.ktlsInfoFromKey(aead, iv, seq)` exports a kTLS snapshot from a
  supplied key, IV, and sequence, and `RecordLayer.ktlsInfo()` remains on the
  bidirectional `RecordLayer`; `ServerHandshake` and `ClientHandshake` kTLS
  exports re-derive the traffic key from the live application secret. On
  aarch64-linux, `RecordLayer.Tx` and `RecordLayer.Rx` are 32 bytes on OpenSSL,
  608 on AWS-LC, and 496 on native (was 88 / 656 / 800) (#275).
- **Breaking:** `RecordBuffer.pos` and `RecordBuffer.filled` change from `usize`
  to `u32` offsets (32 to 24 bytes). `tls_nonblocking.Server` removes the
  public `Engine` union and `Established` struct
  (`tls_nonblocking.Server.Engine`, `tls_nonblocking.Server.Established`) and
  stores pending plaintext as an offset and length; callers that named those
  types must use `tls_nonblocking.Server` methods instead. On aarch64-linux,
  `tls_nonblocking.Server` shrinks from 976 to 312 bytes on OpenSSL, 2,112 to
  1,464 on AWS-LC, and 2,464 to 1,248 on native (#275).
- The TLS key schedule uses `baskingspot/crypto`'s `crypto.hmac` and moves to
  crypto revision `a6b830f`, which also shrinks native `KemKey` from 22,690 to
  65 bytes and native `AeadContext` from 736 to 464 bytes (#275).
- **Breaking:** `ServerHandshake.fin_frag` is removed. `ServerHandshake` now
  reuses `ServerHandshake.Config.reassembly` for the fragmented client flight
  and embeds only a 64-byte inline Finished fallback (`fin_fallback`), so a
  server that reassembles a client Certificate flight now needs reassembly
  storage. Callers that referenced `ServerHandshake.fin_frag` (including
  through `@offsetOf(ServerHandshake, "fin_frag")`) must remove it and supply
  `Config.reassembly`. `tls_nonblocking.Server.HandshakeScratch` removes its
  `reassembly` and `out` fields and replaces them with one shared `storage`
  array, managed internally by `Server`. On aarch64-linux, cumulative since
  v0.9.0, `tls_nonblocking.Server.HandshakeScratch` is 39,272 bytes on OpenSSL,
  41,000 on AWS-LC, and 40,736 on native (was 76,208 / 77,912 / 78,400) (#270).
- **Breaking:** `tls_std.ClientOptions.ValidationError` now includes the full
  `ClientHandshake.Config.ValidationError` set, so an exhaustive switch over
  the old error set stops compiling until it handles the new validation
  errors. Matching by error name is unaffected.
- `ClientHandshake.receiveRecord`, `ClientHandshake.receiveKtlsRecord`, and
  connected `ClientHandshake.handleRecord` now process application-data records
  in place without copying the `ClientHandshake` state into a staged local,
  reserving full transactional staging for cold post-handshake control records.

### Fixed

- `tls_std.Client.connect` now registers generated P-384 keypairs through
  `KeyPairs.useP384` (and generates P-384 when `advertised_groups` or
  `key_share_groups` names `.secp384r1`), instead of assigning `keypairs.p384`
  without marking it derived.

## [0.9.0] - 2026-12-16

### Added

- Native crypto reaches RSA-PSS CertificateVerify signing and loads unencrypted
  RSA PKCS#8/PKCS#1 private keys from PEM and DER. Encrypted PEM remains
  unsupported by the tls loader.
- Native crypto supports standalone ML-KEM-1024 and the
  `secp384r1_mlkem1024` hybrid group, so the native capability row lists all
  three RFC 10024 groups and both standalone ML-KEM parameter sets.
- C ABI: `baskingspot_tls_client_send_alert` encodes an alert, and
  `baskingspot_tls_event.reply_alert` carries the description a failed
  `handle_record` wants sent (RFC 8446 §6.2), or `BASKINGSPOT_TLS_ALERT_NONE`
  when the peer's own alert forbids a reply. `baskingspot_tls_alert` names
  every description the engine can emit. The C ABI's first conformance
  harness, `conformance/src/anvil_client_c.c`, grades the library through the
  TLS-Anvil client parent report (#256).
- `ServerHandshake.peerOfferedGroup`: report whether the last ClientHello that
  parsed advertised a group, so a server can name the groups a peer offered
  after `error.KeyExchangePolicyRejected` rolled the handshake back to
  `wait_ch`. A later ClientHello replaces the retained offer (#261).

### Changed

- **Breaking:** `aead.Error` gained `MessageTooLong`, returned when an AEAD
  plaintext, ciphertext, or AAD exceeds the backend's maximum message length
  (2^31 - 1 bytes). An exhaustive switch over `aead.Error` stops compiling until
  it adds the member.
- ECDSA CertificateVerify verification enforces RFC 3279 canonical DER for the
  signature. A non-canonical signature encoding now returns `InvalidEncoding`
  and maps to `decode_error` instead of returning
  `SignatureVerificationFailed`.
- Private-key loading applies one policy on every backend: RSA 2048-4096 bits,
  P-256/P-384, or Ed25519, with no trailing DER bytes. A P-521 or secp224r1 key
  fails at load (`InvalidEncoding` on libcrypto, `UnsupportedCurve` on native)
  instead of loading and later failing with `UnsupportedKeyScheme`.
- Native handshake and session storage grew with the crypto backend's expanded
  ML-KEM key handles and cached AES-GCM key tables. On aarch64-linux,
  `tls_std.Client` is 223,776 bytes with default buffers, `tls_std.Server` is
  85,248 bytes, and `EstablishedSession` is 2,272 bytes.
- **Breaking:** `baskingspot_tls_client_init_insecure` takes a trailing
  `now_sec`, so a C caller recompiles against the new header. The engine never
  reads the clock, and the old hard-coded zero made every certificate issued
  after 1970 "not yet valid". The leaf purpose checks are unchanged: "insecure"
  means no chain anchor, not no policy (#256).
- TLS-Anvil harness: the Zig client harness no longer clears the client leaf
  policy under `TLS_INSECURE_NO_CHAIN_ANCHOR`, so it grades under
  `.server_auth` like the C harness. TLS-Anvil's leaves carry no EKU or
  KeyUsage, so the cleared checks were no-ops and the report counts do not
  move (#263).

## [0.8.0] - 2026-12-10

### Added

- `ClientHandshake.Config.kem_groups`, `client_hello.EncodeParams.kem_groups`,
  and `ServerConfig.kem_groups`: opt in to standalone ML-KEM-768 (`0x0201`)
  and ML-KEM-1024 (`0x0202`), with server selection ahead of hybrid groups.
  Native supports ML-KEM-768 only. `0x0200` is deliberately absent because
  `crypto.ParameterSet` has no ML-KEM-512 variant (#258).

### Changed

- **Breaking:** `kex.NamedGroup` gained `mlkem768` and `mlkem1024`. A
  consumer that enumerates the group set, or whose switch over it treats an
  unhandled member as an error, stops compiling until it adds both. The
  existing members are unchanged (#258).
- Approved-only builds now advertise ML-KEM-768 and ML-KEM-1024. The
  `crypto` dependency's parameter-set predicate reports the primitive
  rather than the RFC 10024 composition, and FIPS 203 approves ML-KEM, so
  the standalone groups belong in the approved rows (#258).
- The raw `kem_kex` module is engine-internal and is not exported as
  `tls.kem_kex`; standalone ML-KEM remains available through the handshake
  configuration APIs (#258).
- A server now recognizes standalone ML-KEM codepoints while parsing. An
  ML-KEM-only offer to a server whose `kem_groups` is empty fails with
  `KeyExchangePolicyRejected` (`handshake_failure`) rather than the older
  unknown-group `UnsupportedKeyShare` path (#258).

## [0.7.0] - 2026-12-10

### Added

- `ServerHandshake.ServerConfig.classical_groups`: set the classical groups a
  server accepts and their preference order. Null keeps the existing default,
  `&.{}` refuses classical key exchange, and a policy-excluded ClientHello
  fails with `KeyExchangePolicyRejected` (`handshake_failure`) (#257).

### Changed

- **Breaking:** A ClientHello whose implemented groups all fall outside the
  configured `hybrid_groups` and `classical_groups` now fails with
  `KeyExchangePolicyRejected` instead of `UnsupportedKeyShare`.
  `ServerHandshake.AcceptError` gains that member, so an exhaustive caller
  switch stops compiling. Matching by error name is unaffected. The alert
  remains `handshake_failure` (#257).
- **Breaking:** `ClientHandshake.Config.key_share_groups` now replaces only the
  first flight's `key_share` entries. `advertised_groups` separately replaces
  `supported_groups`; null advertises the hybrid policy's groups and every
  present keypair, and null shares one entry per advertised group the client
  can key. A share group must appear in the advertised set, and a hybrid group
  may be advertised without being shared, so a HelloRetryRequest can ask for
  it. Set `advertised_groups = null` with a `key_share_groups` list to
  advertise everything the configuration can offer while sharing only the
  listed groups. To reproduce 0.6.1's behavior, set both fields to the same
  list (#252).

### Fixed

- The `tls_std` and `tls_ktls` modules exported by the package no longer add a
  libc dependency on Linux, so a `-Dcrypto=native` consumer of either module
  links statically. macOS keeps libc for `tls_std`, where
  `trust_store.loadSystem` calls `Certificate.Bundle.rescan` (#254).

## [0.6.1] - 2026-12-08

### Added

- `ClientHandshake.Config.cipher_suites` and `key_share_groups`: pin the first
  flight's cipher suites, and replace its `supported_groups` and `key_share`
  entries with an explicit list. Null keeps the capability table and the
  hybrid policy's groups plus one share per present keypair; a pinned list is
  validated at `Config.validate`, so a group without a keypair is a
  configuration error. Both the shipped benchmark harness and a consumer that
  pins a comparable hello can use these instead of editing ClientHello bytes.

### Fixed

- An explicit `-Dcrypto=aws-lc` build in a devshell that also carries OpenSSL
  now resolves aws-lc's pkg-config modules (`libcrypto-awslc`) instead of
  translating OpenSSL's headers and failing the backend check.

## [0.6.0] - 2026-12-07

### Added

- `HybridPolicy.classical_fallback`: `.allow` (the default) keeps a hybrid
  offer usable against a server that answers classically; `.reject` fails the
  handshake with `ClassicalKeyExchangeRejected` (alert `handshake_failure`)
  before key derivation when the selected group is not a hybrid. A resumed
  handshake reports the group it used through `negotiatedGroup()` (#246).
- ML-DSA authentication (#245): `SignatureScheme.mldsa44/65/87`
  (0x0904/0x0905/0x0906) and the `id-ML-DSA-44/65/87` certificate
  AlgorithmIdentifiers (2.16.840.1.101.3.4.3.17/18/19) parse, chain
  signatures and CertificateVerify verify, and `PrivateKey` signs with an
  ML-DSA credential through `crypto.mldsa` on native, OpenSSL, AWS-LC, and
  BoringSSL. ML-DSA private keys load from a seed-only PKCS#8
  (`-provparam ml-dsa.output_formats=seed-only`); an expanded or both-form key
  is refused. Every backend hedges, so `nonce_mode = .deterministic` returns
  `DeterministicNonceUnsupported` for ML-DSA instead of silently producing
  different bytes per call. `signature_algorithms` and `signature_algorithms_cert` include
  the sets the selected backend supports. The retained leaf-key capacity grows
  from 1,024 to 2,592 bytes and the CertificateVerify signing buffer from 512
  to 4,627 bytes, so a server with an ML-DSA certificate needs a flight buffer
  large enough for the 4,627-byte signature and, for client auth, a leaf
  storage large enough for the certificate.
- The C ABI gains `BASKINGSPOT_TLS_MAX_RECORD_LEN` (16,645) and
  `baskingspot_tls_max_record_len()`, the largest record a caller must be able
  to receive after the post-quantum default. `examples/c_client.c` asserts the
  header and the engine agree, so the two cannot drift.
- `ClientHandshake.negotiatedGroup()`, `ServerHandshake.negotiatedGroup()`,
  and `EstablishedSession.negotiatedGroup()`: the key-exchange group the
  connection settled on. Both roles can read it while connected and after
  extraction, so an application that must not use classical key exchange can
  check it and close the connection. `tls-std` reports it as
  `ServerEngine.negotiatedGroup()` and `Info.group`.
- `KeyPairs.initDeferredWithP384()`: a server-only constructor that defers the
  P-384 public key like the X25519 and P-256 halves. A server that offers
  SecP384r1MLKEM1024 now computes the P-384 public key only when a connection
  selects a group that uses it (#247).
- `tls.capabilities.HybridPolicy.recommended` and
  `capabilities.recommended_server_groups`: the shipped RFC 10024 policy —
  X25519MLKEM768 on a client, both ML-KEM-768 hybrids on a server. Both resolve
  to the classical behaviour on an approved-only build, which has no hybrid
  group.
- `tls.ticket` (`src/ticket.zig`): allocation-free stateless session ticket
  sealing, opening, and rotating `KeyRing` over `std.crypto` AES-256-GCM. Binds
  SNI and ALPN in AAD, enforces expiry and optional age-window policy, clamps
  re-issued tickets to the original `auth_not_after_ms`, and keeps 0-RTT
  disabled (`max_early_data_size = null`) (#244).
- `ClientHandshake.isResumed()`, `SessionTicket.isExpired()`,
  `SessionTicket.matchesServerName()`, and `ServerHandshake.canIssueTicket()`.
  `SessionTicket` records `server_name` and raises `max_identity_len` to 512
  bytes for interop with foreign servers (#244).
- `tls_nonblocking.Client`: `Options.resumption` (`ticket` + `age_ms`) and
  `isResumed()`. Expired or mismatched-host tickets fall back silently to a
  full handshake (#244).
- `tls_nonblocking.Server`: opt-in `Options.issue_tickets` yielding
  `Event.issue_ticket` before extraction, `sendSessionTicket()`,
  `skipSessionTicket()`, and `isResumed()`. Unanswered ticket events discard
  and wipe the prepared `TicketPsk` on the next `next()`, and small RFC 8449
  record limits skip oversized tickets without failing the handshake (#244).

### Changed

- **Breaking:** post-quantum key exchange is on by default. `ClientHandshake`
  advertises and shares X25519MLKEM768, and `ServerConfig.hybrid_groups`
  defaults to both ML-KEM-768 hybrids. SecP384r1MLKEM1024 stays opt-in: it
  requires a configured P-384 keypair, which `initDeferredWithP384` derives
  only when a group needs it. Buffers grow on both roles: the client hello
  carries a 1216-byte key_exchange (1184-byte ML-KEM key plus a 32-byte X25519
  share), 1222 bytes more record than a classical hello, and a server answering
  it emits a ServerHello with an 1120-byte share, 1088 bytes more. An out
  buffer sized for the classical flight fails with `error.BufferTooShort`. Set `hybrid = .empty` or
  `hybrid_groups = &.{}` for classical key exchange only. `tls-std` client and
  server options follow the same defaults.
- Hybrid groups lead `supported_groups` and `key_share` in the client hello, so
  a server that breaks ties by client order reaches the post-quantum group
  first. A classical hello is byte-identical to before.
- The client hello grows by about 20 bytes on every backend that verifies
  ML-DSA: `signature_algorithms` and `signature_algorithms_cert` name the
  ML-DSA sets, which adds four schemes to the first list and six to the
  second. A captured 0.5 hello or an exact-size fixture no longer matches.
- **Breaking:** `handshake_core.Client.acceptHelloRetryRequest` now rejects an
  HRR that names a group the ClientHello did not advertise
  (`error.UnsupportedKeyShareGroup`) or one it already shared
  (`error.IllegalParameter`), per RFC 8446 §4.1.4. The record adapter always
  enforced both; a caller driving the core directly now gets them there.
- **Breaking:** `EstablishedSession.init` takes the negotiated group as a
  fourth argument, `KeyPairs.Public` gains `.p384` (exhaustive switches over it
  must add the arm), and `KeyPairs.useP384()` replaces assigning `p384`
  directly so `derived` keeps meaning "every present key is derived". The
  client refuses a deferred P-384 keypair like the other two.
- **Breaking:** `ServerHandshake.PskLookup.lookup` now takes
  `(context, *const PskQuery, *PskEntry) bool` with `PskQuery` carrying
  `identity`, `obfuscated_ticket_age`, `server_name`, and `selected_alpn`.
  `PskEntry` owns its PSK bytes inline, wipes them after ServerHello key
  derivation, and drops them from post-ServerHello phases. Non-HRR ClientHellos
  call `PskLookup` once per matching identity instead of twice (#244).
- **Breaking:** `ClientHandshake.PskStart.Resumption` now requires `age_ms: u32`
  (encoded as `age_ms +% ticket.ticket_age_add`, RFC 8446 §4.2.11.1) and
  rejects cross-host ticket offers with `error.TicketServerNameMismatch` (#244).
- `ServerHandshake.isResumed()` and `ClientHandshake.isResumed()` return false
  for external PSK handshakes (`kind == .external`). `extractEstablished()`
  zeroes the unusable `resumption_master_secret` on the extracted session (#244).

## [0.5.0] - 2026-12-03

### Added

- Client and server `record_size_limit` configuration negotiates and enforces
  RFC 8449 inbound and outbound record limits, including fragmented server
  flights and KeyUpdate epochs. Connected engines expose
  `maxOutboundPlaintext()` and `maxInboundPlaintext()` for wrapper fragmentation
  and receive-side policy. `ServerHandshake.max_fragmented_flight_out_len`
  bounds worst-case flight output at the minimum legal limit (#238).
- `RecordBuffer.initLimited` detects legal records that exceed sub-16 KiB
  caller storage. `tls_nonblocking.Server` supports 8 KiB RX/TX buffers,
  per-write `writeWithScratch`, idle `detachBuffers`/`attachBuffers`, and a
  caller-owned `OverflowPool` for legal records larger than the receive ring.
  Handshake flight output moved into pooled `HandshakeScratch` (#238).
- `signature.PrivateKey` loads Ed25519 PKCS#8 PEM/DER and RFC 8410 seeds with
  `fromPemAuto`, `fromDerAuto`, and `fromEd25519Seed`. Ed25519 CertificateVerify
  signing and verification work on native, OpenSSL, AWS-LC, and BoringSSL in
  non-approved profiles (#237).
- `ServerHandshake.TicketParams.max_early_data_size` advertises an optional
  RFC 8446 §4.2.10 early-data limit in NewSessionTicket; its default remains
  disabled (#243).
- `ServerHandshake.Credentials.init` validates a certificate chain once and
  retains its required-signature bitset. `ConfiguredCredentials.by_server_name`
  selects pre-validated credentials by SNI with a fallback, and
  `setServerCredentials` supports imperative selection before the server flight
  (#236).
- `tls.handshake` is exported: the event types, error sets, and connected
  record-path helpers the client, the server, and `EstablishedSession` share.
  `tls.handshake.NewSessionTicket` names the type the `new_session_ticket`
  event arm carries; `ClientHandshake.NewSessionTicket` stays as an alias.
- `tls.p384.KeyPair.fromSecret` builds a P-384 keypair from a caller-supplied
  scalar, matching `tls.p256.KeyPair.fromSecret` (#125).
- Native builds register `zig build bench`, including AES-256-GCM seal/open rows
  at 4 KiB and 16 KiB, without linking libcrypto.
- Clients advertise and accept `rsa_pss_rsae_sha256/384/512` in
  `signature_algorithms_cert` on libcrypto and native backends. PSS-signed
  certificate chains can now complete handshakes (#219).
- Servers that request client certificates now accept PSS-signed chains through
  the default certificate policy (#219).

### Fixed

- `Certificate.parse` now enforces constructed DER `SEQUENCE` tags on the outer
  Certificate, `tbsCertificate`, `signatureAlgorithm`, and `SubjectAltName`
  (`GeneralNames`) wrappers unconditionally, closing false-accepts when
  `host_name` is null (such as mTLS client certificates) (RFC 5280 §4.1,
  §4.2.1.6; #239).
- ClientHello2 preserves the configured SNI when the caller reuses the
  ClientHello1 output buffer for a HelloRetryRequest response (#243). Servers
  retain SNI independently of reused ClientHello record storage and match DNS
  hostnames without ASCII case sensitivity (#236).
- `handshake_core.Client` derives application secrets through the server
  Finished, excluding EndOfEarlyData, and wipes handshake-scoped secrets after
  application-key derivation. The record adapter's RFC and OpenSSL early-data
  handshakes pin both behaviors (#242).
- A P-384 keypair draw zeroes the CSPRNG scalar before returning, as the
  P-256 draw already did. Both NIST curves are now one implementation in
  `src/ec_kex.zig`, so a fix to one curve cannot miss the other (#125).
- Builds on aarch64 Linux target the host CPU again instead of pinning
  `apple_m1`. The pin dropped host features such as SVE2 and could emit
  instructions an older core does not implement. A default build now fails if
  its target is not native; pass `-Dtarget` or `-Dcpu` to cross-compile (#229).
- Servers reject a known PSK identity with an invalid binder using
  `error.InvalidPskBinder`, which maps to `decrypt_error`. Unknown identities
  still fall through to certificate authentication (#227).
- External PSK encoding rejects a ClientHello over 2^14 bytes with
  `error.ClientHelloTooLarge` and an oversized extension vector with
  `error.ExtensionTooLong` (#227).
- AEAD decryption securely zeroes the whole output slice on authentication failure
  on every backend. Exact in-place decryption remains supported. Partial input/output
  overlap returns `error.InputAliasesOutput` without modifying either slice.

### Changed

- **Breaking:** `tls_nonblocking.Server.init` now takes a caller-owned
  `Server.HandshakeScratch` and pre-validated `options.handshake.credentials`
  instead of `Options.cert_chain` and `Options.signer`. At `handshake_complete`
  the server releases the scratch and continues with `EstablishedSession`, so
  retired credential DER and private keys can be destroyed while application
  traffic and KeyUpdates continue (#236).
- **Breaking:** `ServerHandshake.ServerConfig` now carries `credentials`,
  including single and candidate-chain configurations, and `Config` plus one
  post-placement `bindStorage` call replace the suite, ALPN, credential, and
  buffer setters. `sendServerFlight` and `sendServerFlightBuffered` replace the
  seven previous flight entry points. The record adapter delegates negotiation,
  transcript, PSK, early-data, client-authentication, and key-schedule state to
  `handshake_core.Server`; failed records and flight emission roll back the
  whole attempted transition so a valid retry starts from the prior epoch (#242).
- **Breaking:** `ClientHandshake.Config` now carries `credentials`,
  `peer_cert_buffer`, ALPN, reassembly, and traffic-secret storage directly.
  The post-init `offerAlpn`, `useHandshakeBuffer`, `useTrafficSecretStorage`,
  `usePeerCertificateBuffer`, `setCredentials`, and `setCertificateChain`
  methods are gone. Pinned wrappers that cannot address their storage during
  `init` call `bindStorage` once after placement. `startWithPsk(out, offer)`
  takes `PskStart.resumption` or `PskStart.external`; resumption early data uses
  `EarlyDataOffer` instead of a boolean, and `startWithExternalPsk` is gone.
  The record engine now delegates protocol, transcript, and key-schedule state
  to `handshake_core.Client`, whose phase union also backs the record adapter
  (#242).
- **Breaking:** Client handshake error aliases include the core protocol error
  set. `errors.classify` and `alert.alertForHandshakeError` cover the added
  level, queue, key-retention, and ticket-encoding failures explicitly.
- Client `processServerHello`, `processHelloRetryRequest`, `processFlight`, and
  `handleRecord` are transactional. In particular, a client Finished encoding
  failure rolls back the entire inbound server flight so the caller can retry
  with a larger output buffer (#242).

- **Breaking:** `ClientHandshake.Event`, `ReceiveEvent`, `KeyUpdateEvent`, and
  `AlertError` are aliases of the shared definitions in `tls.handshake`, so the
  client, the server, and `EstablishedSession` publish one event shape. A
  switch over `ServerHandshake.Event` or `ServerHandshake.ReceiveEvent` must
  now carry a `.new_session_ticket` arm — tickets are server-issued, so a
  server never produces one — and `ClientHandshake.AlertError` gained
  `error.BufferTooShort`.
- **Breaking:** `tls.client_hello` exposes four encoders and one parser instead
  of a telescopic ladder. `encode(out, params)`, `encodedLen(params)`,
  `encodeWithPsk(out, params, psk)`, `encodeRetry(out, retry_params)`, and
  `parse(msg, opts)` replace `encodeWithP256`, `encodeWithP256P384`,
  `encodeWithKem`, `encodeWithHybridGroups`,
  `encodeWithHybridGroupsAndExtensions`, `encodeWithPskAndHybridGroups`,
  `encodeRetryAfterHrr`, `encodeRetryAfterHrrWithHybrid`,
  `encodeRetryAfterHrrWithHybridAndPsk`, `encodedLenWithP256`,
  `encodedLenWithP256P384`, and `parseWithExtensions`. Capabilities travel in
  `EncodeParams`, `PskParams`, and `RetryParams`, so a new knob no longer adds a
  function. `parse` now takes `ParseOptions`, which was already available as
  `parseWithExtensions`; callers pass `.{}` for the previous `parse`.
  `encodeWithPsk` takes `EarlyDataOffer` (`none`/`offer`) instead of an
  `offer_early_data: bool`, and `encodeRetry` returns `PskEncodeResult` so a
  retry binder can be patched.
- **Breaking:** `tls.certificate` has one Certificate encoder and one
  CertificateVerify verifier. `encode(out, request_context, certs_der)` and
  `encodedLen(request_context, certs_der)` replace `encode`,
  `encodeWithRequestContext`, `encodedLen`, and
  `encodedLenWithRequestContext`; a server Certificate passes `&.{}` because
  its request_context is empty. `verifyCertificateVerify(role, msg, pub_key,
  transcript_hash, offered_schemes)` replaces `verifyServerSignature`,
  `verifyServerSignatureWithSchemes`, `verifyClientSignature`, and
  `verifyClientSignatureWithSchemes`; `role` is `tls.certificate.Role`
  (`.client` or `.server`) and selects the RFC 8446 §4.4.3 context string,
  while a null `offered_schemes` skips the offered-scheme filter. The
  `tls.certificate_chain` encoder takes the same `request_context` and no
  longer has a separate `encodeWithRequestContext`.
- **Breaking:** `tls.capabilities` now publishes one `Profile` row per backend
  instead of a dozen named `bool` constants. `supportsServerX25519`,
  `supportsServerP256`, `supportsServerP384`, `supportsClientP384`,
  `supportsServerX25519Mlkem768`, `supportsClientHybridGroup`, and
  `supportsServerHybridGroup` are gone; call `supportsGroup(role, group)` and
  `supportsHybridGroup(role, group)` instead.
- The crypto provider backends moved to `baskingspot/crypto`, which `tls`
  depends on. `zig fetch --save` resolves it automatically; an existing
  `pkg-config` setup needs no change.
- **Breaking:** A known PSK identity whose binder does not verify now aborts
  the handshake with `error.InvalidPskBinder` (`decrypt_error`) instead of
  falling through to certificates, and `ServerHandshake.selectPsk` returns
  that error instead of `null`. RFC 8446 §4.2.11.2 requires the abort, and
  it applies to resumption tickets as well as external PSKs. A bad first
  known binder also aborts rather than trying a later identity (#227).
- **Breaking:** The default `-Dcrypto` value is `native`. Default builds need no
  libcrypto headers or library. Native is for development and iteration, not
  production. No performance measurement against libcrypto or independent
  security review exists for native. Production builds must select
  `-Dcrypto=openssl` or `-Dcrypto=aws-lc`. `-Dcrypto=auto` remains available for
  libcrypto header detection. Native does not support RSA signing, encrypted
  PEM, or ML-KEM-1024. A native server needs an ECDSA P-256/P-384 or Ed25519
  credential. Native loads Ed25519 keys, verifies Ed25519 chain signatures, and
  signs and verifies Ed25519 CertificateVerify (#199, #237).
- Certificates issued by an RSASSA-PSS SubjectPublicKeyInfo key now fail with
  `error.CertificateSignatureAlgorithmUnsupported`. The `rsa_pss_pss_*` schemes
  and RFC 4055 §3.3 parameter validation remain unsupported instead of using
  the `rsa_pss_rsae_*` mapping (#219).

### Removed

- `tls.x25519.toProvider`, `tls.p256.toProvider`, and `tls.p384.toProvider`.
  Nothing in the tree called them; a negotiated group is already an `EcCurve`
  value, and a keypair is built from the curve type.

## [0.4.6] - 2026-11-23

### Added

- `cryptoLibs(b)` in `build.zig` reports the libcrypto-family pkg-config
  modules this build resolved: `libcrypto`/`libssl`, `libcrypto-awslc`/
  `libssl-awslc`, or the bare library name. A consumer that compiles its own C
  API against the same library reaches it with
  `b.lazyImport(@This(), "tls")` and passes `.crypto`/`.ssl` to
  `linkSystemLibrary`, so both builds name one library (#223).

## [0.4.5] - 2026-11-23

### Added

- `-Dcrypto=native` selects an opt-in, primitive-only backend over `std.crypto`.
  X25519, P-256/P-384 ECDH, all three TLS AEAD suites, SHA-256/SHA-384, HMAC,
  HKDF, and raw-seed Ed25519 operations work without libcrypto. ECDSA P-256 and
  P-384 support CertificateVerify signatures and certificate chains. Chains
  also support Ed25519 signatures and RSA PKCS#1 v1.5 chain signatures with
  SHA-256/384/512, and verify RSA-PSS CertificateVerify with those hashes.
  Native loads unencrypted P-256/P-384 PKCS#8 and SEC1 keys from PEM and DER,
  and Ed25519 seeds from PKCS#8. These keys can pair with their leaf
  certificates. The backend supports RFC 10024 `x25519_mlkem768` and
  `secp256r1_mlkem768` key exchange in both roles.
- Native RSA signing and encrypted PEM remain unsupported, with named errors.
  Use `-Dcrypto=openssl` or `-Dcrypto=aws-lc` for those capabilities.
  ML-KEM-1024 and `secp384r1_mlkem1024` remain unsupported (#199, #215, #216).
- Native client and server handshakes exchange application data in memory, over
  TCP, and against OpenSSL in both roles. Conformance cases that require absent
  RSA signing or ML-KEM-1024 capabilities report `UNSUPPORTED` with the backend
  and capability names (#199).
- The `hkdf.Hkdf` type constructor is public for backends that select their own
  runtime and comptime hash pair.
- `ServerHandshake.setCredentialCandidates` and `handshake_core.Server.selectCredentials`
  select the first configured certificate chain and signer whose CertificateVerify
  scheme and certificate-chain signature algorithms satisfy the client's offers.
  `ServerHandshake.setCredentials`, `setCertificateChain`, and
  `setCredentialCandidates` now return `CredentialError!void` so empty,
  malformed, or unsupported certificate chains fail at configuration time instead
  of on every handshake (#209).

### Changed

- Native key loading reads every block in a PEM file and returns the first key
  block, so `openssl ecparam -genkey` output and a combined
  certificate-then-key file load as they do on libcrypto (#218).
- Native decompresses a compressed SEC1 public key before it compares the point,
  and returns `error.UnsupportedPointFormat` for a hybrid point.
- Native returns `error.InvalidPrivateKey` for a scalar of zero or at least the
  curve order when it loads a key or constructs one from a scalar, instead of
  `error.LibcryptoFailed`.
- `PrivateKey.fromDer` and `fromPem` return the backend's key-load error set,
  and `fromP256Scalar` returns the backend's scalar-key set.
  `error.DeterministicNonceUnsupported` left all three, and
  `error.UnsupportedKeyScheme` stays on `fromPemAuto`, which is the only loader
  that infers a scheme. Native adds `error.InvalidPrivateKey` to its set.
- X.509 RSA SubjectPublicKeyInfo parsing is stricter on every backend.
  `rsaEncryption` requires exactly NULL parameters. RSASSA-PSS parameters are
  optional and absent means unrestricted. `PubKeyAlgo.rsassa_pss` now carries
  `?PssParameters` instead of no payload. RSAPublicKey INTEGERs must be
  positive and minimally encoded. The verification-only RSA module removed
  `PSSSignature.fromBytes` and `PKCS1v1_5Signature.fromBytes`; use `verifyDer`
  for slice-based verification (#215).
- Backend EC key handles can hold inline native bytes. Their cleanup functions
  take a pointer to the handle, so native erases caller-owned key material (#199).
- `-Dcrypto-fips` is now `-Dcrypto-approved-only`, `capabilities.is_fips` is
  `capabilities.approved_only`, and the backend identities are
  `openssl-approved` / `aws-lc-approved`. The option selects an
  approved-algorithm policy: AES-GCM suites, P-256/P-384 groups, and the
  corresponding signature schemes. It never made tls a FIPS 140-3 validated
  module and no longer implies it, because the key schedule, all randomness,
  signature verification, and on OpenSSL the transcript hash and EC key
  construction run outside the linked module. `PRODUCTION_READINESS.md` lists
  the split. `capabilities.cipher_suites`, `supportsCipherSuite(suite)`,
  `supportsGroup(role, group)`, `supportsCertificateVerifyScheme(scheme)`, and
  `supportsCertificateSignatureScheme(scheme)` are new.
- An approved-only build no longer advertises X25519, which the FIPS 140-3
  implementation guidance excludes from key agreement, and a client in that
  build sends a P-256 first flight instead. Certificate-chain signature
  schemes in the approved table now include RSASSA-PKCS1-v1_5 and Ed25519,
  which FIPS 186-5 approves.
- A ClientHello with no backend-supported handshake signature scheme returns
  `error.NoCommonSignatureScheme` instead of the removed
  `client_hello.ParseError.UnsupportedSignatureScheme` member. The peer alert is
  now `handshake_failure` (40) instead of `illegal_parameter` (47).
  `errors.classify` returns `.protocol` instead of `.certificate`, and `tls-std`
  returns `HandshakeProtocolError` instead of `CertificateVerificationFailed`
  (#208).
- ECDSA P-256/P-384 signing now runs in-tree on OpenSSL, AWS-LC, and
  BoringSSL. `PrivateKey.nonce_mode = .deterministic` no longer depends on an
  OpenSSL 3 provider and produces the same RFC 6979 signatures on each backend.
  The default `.random` mode keeps randomized nonces by adding fresh OS entropy
  under RFC 6979 §3.6. RSA-PSS signing still uses libcrypto (#82, #183).
- `tls` requires Zig 0.17. The 0.16 lane is gone: `build.zig.zon` asks for
  0.17.0 in the root, integrations, and conformance, the `.#zig-old` shell and
  the 0.16 CI lane are removed, and the 0.16-only code paths and shims are
  deleted. `tls_nonblocking.SocketClient` deadlines always use
  `Io.Operation.net_read`, the cancel hook polls every 100 ms, and
  `error.DeadlineUnsupported` is removed; an Io implementation that cannot wait
  concurrently reports `error.ConcurrencyUnavailable`.

### Fixed

- The build resolves the libcrypto family through pkg-config, so an aws-lc
  package that installs `libcrypto-awslc`/`libssl-awslc` with headers under
  `include/aws-lc` links and translates instead of failing with
  `unable to find dynamic system library "crypto"`. Unprefixed packagings keep
  linking `-lcrypto`/`-lssl`. A prefixed aws-lc build (`symbolPrefix` set)
  remains unsupported: translate-c cannot evaluate the prefix header's
  token-pasting aliases, so build the package with `symbolPrefix = null` (#223).
- Both server engines (`ServerHandshake` and `handshake_core.Server`) enforce
  `signature_algorithms_cert`, falling back to `signature_algorithms` when
  omitted, during certificate selection, including RSASSA-PSS-signed
  certificates (`rsa_pss_rsae_sha256/384/512`). An incompatible chain returns
  `error.NoCommonSignatureScheme` and maps to fatal `handshake_failure` before
  any Certificate message is sent. `ClientHandshake` and `handshake_core.Client`
  apply the same effective offer to server chain verification (#209).
- A certificate-authenticated server selects CertificateVerify only from the
  client's offered schemes. No match for the configured credential fails with
  fatal `handshake_failure` before signature generation (#208).
- `handshake_core.Client` selects client CertificateVerify only from the
  CertificateRequest offer. An empty intersection returns
  `error.NoCommonSignatureScheme` before authentication output and maps to
  fatal `handshake_failure`. `handshake_core.Server` preserves the same
  parse-time error instead of mapping it to `unexpected_message` (#212).
- A native server with no signature scheme in common with a ClientHello now
  sends `handshake_failure` instead of `illegal_parameter`. ECDSA verification
  classifies a point-at-infinity public key as an invalid encoding (#199).
- `tls_std` fills every eligible `Io.Reader.readVec` destination slice from the
  pending TLS record. A small first slice no longer makes std buffer that record
  and return zero to the caller. Direct single-slice reads and the `read_buffer`
  capacity are unchanged (#189).

## [0.4.4] - 2026-11-16

### Added

- `tls_nonblocking.SocketClient.Options.trust` is one decision: `.pem` for PEM
  blocks the adapter parses and owns, `.bundle` for a trust store the caller
  loaded and keeps, `.none` for no anchors. A borrowed store must outlive the
  `SocketClient` and must not be mutated or deinitialized while it is borrowed.
  This replaces `Options.ca_pem`; use `trust = .{ .pem = pem }`.

### Changed

- `tls_std.Server.accept` takes a `*Scratch`, one per worker, and the finished
  connection holds the established session instead of the handshake engine and
  its ClientHello reassembly buffer. With default buffers a `tls.Server` is
  83,768 bytes rather than 135,184: 51,416 fewer per connection, about 514 MB
  across 10,000 idle connections. Declare `var scratch: tls_std.Server.Scratch
  = .init;` beside the accept loop and pass `&scratch`. `Config.reassembly_storage`
  now sizes that scratch on a server. The client is unchanged (#169).
- CertificateVerify verification runs in-tree for every scheme tls accepts:
  ECDSA on `std.crypto` and RSA-PSS on the in-tree RSA module. A peer can no
  longer reach the libcrypto backend through a signature, and
  `certificate.VerifyError` no longer carries `LibcryptoFailed`. Two limits
  move with it: an RSA leaf key must have a 128, 256, 384, or 512-octet modulus
  (1024, 2048, 3072, or 4096 bits; before, any key from 1024 to 8192 bits was
  accepted), and an RSAPublicKey with trailing bytes is rejected by the shared
  parser.

### Fixed

- RSA-PSS verification now derives EM per RFC 8017 §8.1.2 step 2c and checks
  the whole padding run per §9.1.2 step 10. The in-tree verifier checked one
  octet of that run, which weakens the encoding check, and it aborted a Debug
  or ReleaseSafe build when a modulus has a leading octet of 0x01 (its bit
  length is one more than a multiple of eight). No handshake in an earlier tag
  reached this verifier, because CertificateVerify
  used the backend and chain verification only ever used PKCS#1 v1.5. Direct
  callers of the public `tls.Certificate.rsa.PSSSignature.verify` in v0.4.2
  were exposed (#183).

## [0.4.3] - 2026-11-16

### Changed

- `tls_nonblocking.SocketClient.Options.cancel` now covers the connection, not
  only the handshake: the hook is consulted between application-data reads and
  a pending read ends with `error.Canceled` within the 100 ms poll interval.
  This reverses 0.4.2, where the hook was cleared when the handshake ended. The
  `context` pointer must now outlive the `SocketClient`; a hook scoped to the
  connect call is a use-after-free. With a hook set, every application read
  takes the batch read path with a 100 ms cap instead of one plain read.

## [0.4.2] - 2026-11-15

### Added

- `handshake_core.Server.selectedGroup()` returns the key-share group to answer
  with: the first of `Server.group_preference` (x25519, secp256r1, then
  secp384r1 when a P-384 keypair is set) that the ClientHello carried a share
  for. Null means no usable share, so the caller sends HelloRetryRequest.
- `tls_nonblocking.SocketClient.Options.cancel` runs a caller hook at the top
  of each handshake step and at least every 100 ms while a handshake read
  waits. Returning true ends `init` with `error.Canceled`, so a dialer can
  abandon a black-holed handshake instead of waiting for the read deadline. The
  hook is cleared when the handshake ends, so a live connection never slices a
  read it cannot cancel. A poll timeout retries the read and does not set
  `expired()`; only a real deadline does. On Zig 0.16 the runtime cannot bound
  a socket read, so the hook runs between steps only and `deadline_ns` keeps
  its meaning. The socket stays caller-owned, and a failed `init` is still safe
  to `deinit`.
- A verified certificate's identity is readable without a second X.509 parser.
  `Parsed.subjectAttributes()` and `issuerAttributes()` walk the distinguished
  name as `NameEntry` values (modeled attribute or raw OID, plus the string
  with its ASN.1 encoding), `Parsed.subjectAltNames()` walks the SANs as
  `GeneralName` values, and `DirectoryString.write` renders one value into an
  `Io.Writer`. Nothing allocates and nothing is decoded until it is rendered.
  `write` transcodes BMPString and UniversalString, and escapes C0 controls,
  DEL, and invalid UTF-8, because the text came from the peer (#172).
- `tls.der.validCertificate` checks the DER envelope of a certificate without
  decoding its fields: one SEQUENCE that fills the buffer, three children, and a
  tbsCertificate with its mandatory fields. It exists so a caller can refuse
  malformed DER before std's unchecked `der.Element.parse` walks it.
- `tls_std.trust_store` loads trust anchors from PEM bytes, a file, or the OS
  store, and rejects a block whose DER envelope is malformed.
- `handshake_core` carries QUIC transport parameters (RFC 9001 §8.2) in both
  directions. `Client.receiveExtensions(allowed, slots)` and
  `Server.receiveExtensions(allowed, slots)` name the extension types to keep
  and the caller-owned slots to keep them in, and `peerExtensions()` returns what
  the peer sent, in wire order. The bytes borrow the peer's message, so copy them
  before the next call into the core. `Server.sendExtensions(extras)` adds the
  server's own to EncryptedExtensions, and `flightBufferLen` counts them. A
  client that allows nothing still refuses an unexpected extension with
  `error.UnsupportedExtension`; a server ignores an unlisted one. A listed type
  with no free slot is `error.ExtensionSinkFull`.
- `tls.KeyPairs` is exported. `handshake_core.Client.useKeypairs`, `startEncoded`,
  and `Server.useKeypairs` take it, and before this it had no public name, so a
  consumer could not call them.
- `handshake_core.Server.applicationSecrets()` returns the application traffic
  secrets once `sendFlight` has derived them, and null before. A QUIC server
  needs them to protect 1-RTT packets (RFC 9001 §4.1.1).
- `client_hello.parseWithExtensions(msg, ParseOptions)` keeps the extensions the
  caller allows in `Parsed.extensions`. `parse` is unchanged.
  `extension_type.ExtensionSink` is the sink type; `encrypted_extensions.ExtensionSink`
  stays as an alias.

### Changed

- `alert.alertForError` answers every engine error with the alert RFC 8446 §6.2
  defines for it, and `alert.alertForHandshakeError` replaces the old
  fall-through with a switch that is exhaustive over the engine's error set: a
  new error does not compile until someone decides what the peer is told. 27
  errors that reached `internal_error` now say what actually happened —
  `unexpected_message` for a HelloRetryRequest, a record with the wrong content
  type, or a post-handshake flood; `decode_error` for a malformed ALPN entry;
  `bad_certificate` for an oversized chain or a repeated extension;
  `decrypt_error` for a certificate signature that did not verify. The rest are
  ours by fault (buffer sizing, caller options, missing backend capability) and
  stay `internal_error` deliberately, each with a reason at its arm (#171).
- An address-literal `host_name` sends no SNI. `host_name` is both the SNI value
  and the certificate reference identity, and RFC 6066 §3 forbids a literal
  IPv4 or IPv6 address in the `server_name` extension. The extension is now
  omitted for an address, the way every other TLS stack does it; the
  `iPAddress` SAN check still runs against the same `host_name` (#178).
- `tls_std` reports why a certificate was refused instead of one opaque
  `CertificateVerificationFailed`: `CertificateExpired`, `CertificateNotYetValid`,
  `CertificateHostMismatch`, `CertificateIssuerNotFound`, and
  `CertificateSignatureInvalid`, on both `ConnectError` and `AcceptError`
  (`AcceptError` has no hostname cause). A cause with no distinct corrective
  action stays `CertificateVerificationFailed` (#173).
- Hostname verification accepts an address literal. `Policy.host_name` with an
  IPv4 or IPv6 address is compared against `iPAddress` subjectAltName entries
  instead of `dNSName` (RFC 9525 §6.2.1), in the four-octet and sixteen-octet
  forms, with an IPv4-mapped address treated as its IPv4 address. A DNS
  reference still matches `dNSName` only, and a wildcard still matches no
  address. Before this, an address literal could only connect with
  `host_name = null`, which disables the check (#176).
- `tls_std` with `Verify.system_bundle` reads the Linux trust store itself
  instead of calling `Bundle.rescan`. A truncated certificate in `/etc/ssl/certs`
  is now `error.CertificateVerificationFailed`; before this it panicked a Debug
  or ReleaseSafe build and read out of bounds in ReleaseFast (#177). macOS still
  rescans the keychain, whose binary store format std owns.

### Fixed

- `handshake_core.Server.provideClientHello` no longer fails with
  `error.HybridServerUnsupported` when the ClientHello carries an RFC 10024
  hybrid share such as Go 1.24's default X25519MLKEM768. The share is skipped
  and a classical one is selected, as RFC 8446 §4.2.8 requires.
- `handshake_core.Client` derives its application traffic secrets over the
  transcript through the server Finished, as RFC 8446 §7.1 requires. A client
  that sent a Certificate and CertificateVerify hashed those in as well, and so
  disagreed with its server on every 1-RTT key.
- `handshake_core.Client.applicationSecrets()` returns null until
  `sendClientFinished` has derived them. Before this it copied uninitialized
  bytes, and a caller could install 1-RTT keys from them.

## [0.4.1] - 2026-11-12

### Changed

- The `stdx` pin is v0.4.0, so one stdx instance serves every graph that also
  holds stdx directly. Additive over 0.3.0: no API change for tls.

## [0.4.0] - 2026-11-11

### Removed

- `tls_xev`, the `.xev` dependency option, and the root package's libxev
  dependency. A consumer that imports `tls_xev` must drive the engine from its
  own libxev completions, use `tls_nonblocking`, or stay on v0.3.0. The module
  is no longer exported, and `.xev = true` in `b.dependency("tls", ...)` now
  fails with `error: invalid option: "xev"`.

## [0.3.0] - 2026-11-10

### Added

- `Certificate` exposes the bounds-checked X.509 parser. PEM anchor validation uses it before the standard-library bundle parser.
- `handshake_core.Server` derives the shared secret too, so no public entry in
  either role accepts one. The server retains the client's classical key shares
  from the ClientHello in caller-owned storage (`usePeerShareStorage`, sized by
  `peer_share_storage_len`) and derives in `provideServerHello` from its own
  keypairs (`useKeypairs`). A short buffer is
  `error.PeerShareStorageTooSmall`, never a truncated share, and a ClientHello
  offering RFC 10024 hybrid is `error.HybridServerUnsupported` because the core
  has no server-side KEM path yet. The retained shares are public material and
  are not zeroized; the keypairs are, in `deinit`.
- `handshake_core.Client` derives the shared secret itself. `provide` takes the
  ServerHello and nothing else: the client retains the keypairs from
  `startEncoded`/`startEncodedWithPsk` (or `useKeypairs` for a caller-encoded
  ClientHello) and derives classical ECDHE and RFC 10024 hybrid alike. Both the
  ephemeral keypairs and the retained KEM key are secret state, zeroized in
  `deinit`. `offerHybrid` sets the hybrid policy and optional initial share;
  `capabilities.HybridPolicy` is the one policy type, and
  `ClientHandshake.HybridPolicy` aliases it. A caller can no longer hand the
  core a shared secret, so it cannot hand it the wrong one.
- `tls_nonblocking.Client`: a caller-driven TLS 1.3 client with the same shape
  as `Server` — caller-owned buffers, one outbound record at a time, no
  thread and no blocking call. Events are `need_input`, `need_output`,
  `progress`, `handshake_complete`, `application_data`, `key_update`,
  `new_session_ticket`, `close_notify`, and `closed`; `close_notify` stays
  distinct from `closed` because RX can end while TX stays open (RFC 8446
  §6.1). ALPN is reported, not enforced: a caller that requires `h2` checks
  `selectedAlpn()` after `handshake_complete`. Trust anchors come from
  `Options.ca` (Baskingspot issue #167).
- `tls_nonblocking.SocketClient` is a blocking TLS client over a caller-owned `std.Io.net.Stream`. It exposes plaintext byte interfaces and preserves TLS errors through diagnostic methods. Read deadlines include handshake waits and exclude writes. Future deadlines require Zig 0.17. Zig 0.16 reports `DeadlineUnsupported` for future waits. The caller owns the socket.
- `tls_nonblocking.anchors.build` parses PEM trust anchors into an owned bundle. A parse failure discards the incomplete bundle.
- `ClientHandshake.NewSessionTicket` is public, so a caller can name the type
  its `new_session_ticket` event carries.
- `tls_nonblocking.anchors.addCertsFromPemBytes` loads trust anchors from PEM
  bytes into a caller-owned `Certificate.Bundle`, so a client handed a CA in
  memory no longer needs a file on disk. It returns the number of anchors
  added, because std drops an expired or unrecognized one silently (#175).
- Caller-supplied TLS extensions: `extension_type.ExtraExtension` rides `ClientHello` or `EncryptedExtensions` as opaque bytes, and `Config.required_extensions` makes an absent one fail the handshake with `error.MissingRequiredExtension` and `missingExtension()` naming the type. The peer sees `missing_extension` (RFC 8446 §6.2). Every existing encoder signature is unchanged; the extensions-aware forms are new functions. QUIC transport parameters need nothing more from tls than this.
- `ClientHandshake.clientFinishedMessage` and `ServerHandshake.processClientFinishedMessage` exchange the Finished as bare handshake messages, for a caller that owns its own record layer (QUIC CRYPTO frames). Both enter the same state machine as the record paths: `clientFinished` and `processClientFinished` are now thin wrappers around the shared assembly and verification code, and the record output is unchanged. The bare client path rejects a 0-RTT handshake with `error.EarlyDataUnsupported`, because EndOfEarlyData is not part of that flight; it classifies as an internal limitation, not a peer protocol error.
- `ClientHandshake` and `ServerHandshake` can retain the TLS 1.3 traffic secrets when the caller asks: set `Config.traffic_secrets` or call `useTrafficSecretStorage`, and `trafficSecrets()` returns them. Without it the engine derives and wipes exactly as before, and the accessor returns `error.NotRetained` rather than zeros. `traffic_secrets.TrafficSecrets.expand` applies HKDF-Expand-Label to a held secret for callers that derive their own keys, such as QUIC (RFC 8446 §7.1, RFC 9001 §5.1).

### Changed

- The tree builds and tests on Zig 0.16 and 0.17 from one source. `nix develop`
  is 0.17; `nix develop .#zig-old` is 0.16. `just check` runs the Debug and
  release-mode suites on whichever compiler the shell carries, and CI runs the
  full gate on 0.17 plus `just check` on 0.16 (#174). The minimum supported Zig
  is still 0.16.
- `tls_std`, `tls_nonblocking`, and `tls_ktls` build and test on Zig 0.17 as well as 0.16. `tls_xev` stays 0.16 because its pinned libxev commit does not implement the 0.17 `std.Io` vtable.
- `alert.alertForError` returns `?Description` and maps `error.PeerAlert` to null. The peer already sent its own alert, so answering it with another alert — previously `internal_error` — blamed the wrong side (RFC 8446 §6.2). Integrations drop their `PeerAlert` special case.

### Fixed

- `tls_nonblocking.anchors` returns `InvalidCertificateDer` for certificates with excessive fields instead of an integer-overflow panic.
- `SocketClient.init` rejects out-of-order handshake application data with `UnexpectedRecord` instead of a loop without progress.

## [0.2.1] - 2026-11-05

### Fixed

- The source archive no longer carries `docs/`, so `zig fetch` pulls 826 KB instead of 10.3 MB. The release workflow refuses an archive over 2 MiB, so research cannot creep back in (#170).

## [0.2.0] - 2026-11-05

### Added

- `tls_nonblocking.Server`: a caller-driven TLS 1.3 server with caller-owned buffers, incremental handshake progress, and explicit backpressure (#167).

### Changed

- `ServerHandshake.init` now takes reusable `ServerConfig` policy separately from per-connection `Config` keys, random, and buffers. `tls_nonblocking.Server.init` takes the same split, so listener `Options` cannot hold ephemeral connection state (#168).

## [0.1.1] - 2026-10-31

### Changed

- `ClientHandshake.Config` and `ServerHandshake.Config` are options bags
  again: build them as a struct literal with the required fields named, and
  drop `Config.init`. The client's `bundle`, `insecure_no_chain_anchor`,
  `alpn_protocols`, `hybrid`, and `reassembly`, and the server's optional
  fields, carry their defaults again. `ClientHandshake.init(.{ ... })` reads
  as one value instead of an argument order plus post-construction writes.

## [0.1.0] - 2026-10-30

### Added

- `ServerHandshake.PskEntry.alpn`: optional ALPN of the connection that
  issued the ticket, required for 0-RTT acceptance (#161).
- `ClientHandshake.SessionTicket.alpn_protocol`: ALPN of the session that
  issued the ticket; `deriveSessionTicket` records it so a resumption can
  check it against accepted early data (#162).

### Changed

- Public structs no longer accept a bare `.{}` or a partial literal; start from
  the named constructor and assign any fields you override. Construction
  changed for `ClientHandshake` (`init(Config.init(...))`),
  `ClientHandshake.Config.init`, `ClientHandshake.HybridPolicy.empty`,
  `ClientHandshake.SessionTicket.init`, `ServerHandshake`
  (`init(Config.init(...))`), `ServerHandshake.Config.init`,
  `ServerHandshake.PskEntry.init`, `ServerHandshake.TicketPsk.init`,
  `EstablishedSession.init`, `Outbox.init`, `RecordBuffer.init`,
  `RecordLayer.init`/`KtlsInfo.init`, `encrypted_extensions.Options.init`/
  `Parsed.empty`, `client_hello.Parsed.init`/`SupportedGroups.empty`,
  `certificate.Policy.init`, `certificate_parser.Parsed.init`,
  `signature.PrivateKey` loaders, `handshake_key_pairs.KeyPairs` constructors,
  and `frame.Header.init`.
- C ABI names are `baskingspot_tls_*`, with `include/baskingspot_tls.h` and
  `libbaskingspot_tls.a`. Rename every `ztls_*` call, `ZTLS_*` enumerator, and
  `#include "ztls.h"`, and link `-lbaskingspot_tls`. The C surface has never
  been released, so there is no compatibility alias (#149).

### Fixed

- Client `wait_sh` handlers are transactional: a rejected ServerHello or
  HelloRetryRequest (e.g. `BufferTooShort` from a large HRR cookie) no longer
  leaves the transcript union collapsed, so retrying with a larger buffer or
  processing the next record no longer reads an inactive union field (#158).
- Client now aborts with `error.IllegalParameter` (illegal_parameter alert)
  when a server accepts 0-RTT under a cipher suite or ALPN that differs from
  the ticket's, per RFC 8446 §4.2.10 (#162).
- C ABI: `baskingspot_tls_client_init_insecure` now copies `host_name` into
  handle-owned storage (caller may free/overwrite it after init), treats an
  empty string as no SNI, and rejects names over 253 bytes with
  `BASKINGSPOT_TLS_ERR_HANDSHAKE_FAILURE` (#159).
- `ServerHandshake` ClientHello processing is now transactional: a
  ClientHello that fails after PSK selection no longer leaves its PSK, 0-RTT
  key, or other negotiation state for the next ClientHello, and a failed
  HelloRetryRequest no longer leaves half-armed retry state (#160).
- `ServerHandshake` now accepts early data only when the RFC 8446 §4.2.10
  preconditions hold: first offered identity, exact ticket/negotiated cipher
  suite equality, and ticket/selected ALPN equality; otherwise the offer is
  declined and in-flight 0-RTT records are skipped (#161).
- The CertificateVerify RSA key loader (`rsaPublicKeyFromDer`) now rejects
  degenerate peer keys — trailing bytes after the RSAPublicKey, an even or
  1-valued or wider-than-32-bit public exponent, and an even or out-of-range
  (below 1024 or above 8192 bits) modulus fail with `error.InvalidEncoding`
  before any signature verification. An exponent-1 key previously made the
  RSA public operation the identity, so any well-formed PSS encoding verified
  as a CertificateVerify signature (#157).
- Name constraints: a zero-length dNSName constraint now matches every DNS
  name per RFC 5280 §4.2.1.10, so an excluded empty dNSName rejects any leaf
  DNS SAN or Common Name fallback beneath that CA (#154).
- Name constraints: an excluded dNSName now rejects a wildcard SAN whose
  single-label expansion set intersects the exclusion (e.g. SAN
  `*.example.com` under excluded `secret.example.com`); this deliberately
  diverges from OpenSSL 3.6, which still compares the wildcard label
  literally (#156).
- Chain verification: `certificate.parse` and `certificate.parseClientChain`
  now apply the leaf's role EKU to every in-chain issuer and to the trust
  anchor — an issuer carrying an ExtendedKeyUsage extension must include the
  role OID or id-kp-anyExtendedKeyUsage, otherwise the chain fails with
  `error.CertificateExtendedKeyUsageRejected` (#155).
- `certificate_policy.verifyIssuerUsage`, `findVerifiedIssuerInBundle`, and
  `verifyAgainstBundle` take a new `role: LeafUsage` parameter (#155).
