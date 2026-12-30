# ztls — Design & Research Notes

TLS 1.3 framing library in Zig. Sans-I/O. Caller-owned TLS buffers. Production
crypto is delegated to the libcrypto family: OpenSSL/libcrypto first, AWS-LC as
a first-class design target, and BoringSSL later if its API surface earns it.
Everything else is ours.

---

## Goals

- **TLS 1.3 only** (RFC 8446). No 1.2 fallback, no negotiation theater.
- **Correctness and performance are co-equal first-class goals.** Not
  "correctness first, optimize later" — both matter from the start. A correct
  slow implementation isn't a milestone, it's a dead end.
- **No ztls-owned allocations in the TLS engine.** Caller owns all TLS buffers.
  The engine holds no heap state and never performs transport I/O. Production
  libcrypto-family backends may link libc and may perform backend/provider-owned
  allocation during setup or primitive initialization; those allocations must be
  explicit in the backend contract and must not leak into ztls buffer ownership.
- **No I/O.** The engine is a pure state machine: you feed it bytes, it gives
  you bytes back. Where those bytes come from and go is entirely the caller's
  problem.
- **Zero unnecessary copies.** No memcpy or memmove unless unavoidable.
  Design the API and buffer layout to allow in-place and zero-copy paths.
- **Memory-conscious struct design.** Use packed structs, unions, and bit
  fields intentionally. Every byte of struct size is a choice. Profile
  struct layouts. Don't waste cache lines.
- **SIMD where it matters.** Zig exposes SIMD via `@Vector`. AES-GCM, ChaCha,
  SHA-256, and record scanning are all candidates. Measure first, then apply.
- **Use the audited backend for provider-sensitive production primitives.**
  OpenSSL/libcrypto is the first concrete backend target. AWS-LC remains
  first-class in the architecture. The default native backend uses
  `std.crypto`, in-tree code, and vendored fastp/fastpq; it is production-supported
  after the December 2026 review (#199). ECDSA P-256/P-384 signing runs in-tree
  (#183): on libcrypto builds the scalar
  is copied out of the provider key and signed over `std.crypto` arithmetic; on
  native P-256 uses `std.crypto`/`p256_nistz` and P-384 uses the vendored fastp
  engine. P-521/SHA-512 signing uses `crypto.p521` and fastp on every backend.
  ECDSA P-256/SHA-256, P-384/SHA-384, and (where the compiled fastp engine backs
  it) P-521/SHA-512 verification, for CertificateVerify and certificate chains,
  routes through the provider seam: `p256_nistz`/`fastp` on native and
  `EVP_DigestVerify` on libcrypto. Other ECDSA hash pairings and compressed
  P-256/P-384 points stay on `std.crypto`; RSA (PSS and PKCS#1 v1.5) and
  Ed25519 verify in-tree on every backend. ML-DSA verification and signing call
  the provider seam on libcrypto backends and the crypto package's fastpq or
  in-tree implementation on native (#245). The vendored `fastp`/`fastpq` C and
  assembly engines are trusted code on supported targets. ztls owns TLS framing,
  transcripts, alerts, record sequencing, and caller-buffer discipline.
- **Linux and macOS only.** No Windows. Design for real targets.
- **Higher-level wrappers are separate.** If someone wants a `net.Stream`
  adapter or an async wrapper, that's a thin layer on top, not baked in.
- **Every line of code is a cost.** Write less code. Each line must justify its
  existence. Prefer deletion over addition. Prefer clarity over cleverness, but
  never at the cost of correctness or performance.
- **Profile, disassemble, benchmark everything non-trivial.** Intuitions about
  performance are wrong. Check the asm. Measure wall time. Use perf/Instruments.

---

## What We Are Not Doing (Yet)

- TLS 1.2 or earlier.
- DTLS.
- Post-handshake client authentication.

---

## Prior Art & References

### BearSSL

The spiritual predecessor. Key ideas we're stealing:

- **Zero dynamic allocation.** The context structs are fixed-size; caller
  allocates them wherever (stack, static, heap — doesn't matter).
- **No I/O.** The engine exposes four channels via buf()/ack() pairs:
  - `sendapp` — write plaintext into the engine
  - `recvapp` — read plaintext out of the engine
  - `sendrec` — get TLS records to send over the wire
  - `recvrec` — feed raw bytes received from the wire into the engine
- **State machine.** `br_ssl_engine_current_state()` returns a bitmask of
  which channels are open. The caller drives the loop.

Source: https://bearssl.org/api1.html  
TLS 1.3 status (BearSSL doesn't support it, ironically): https://bearssl.org/tls13.html

### rustls

Rust's premier TLS library. No I/O, but does allocate.

- `read_tls(reader)` / `write_tls(writer)` for the record layer
- `process_new_packets()` advances the state machine after feeding data
- Plaintext is accessed via `reader()` / `writer()` interfaces
- The "encrypted pipe" model is a clean mental model even if the API is more
  opaque than BearSSL's

We want BearSSL's allocation discipline with a more Zig-natural API than
BearSSL's C.

Source: https://docs.rs/rustls/latest/rustls/  
Architecture: https://github.com/rustls/rustls/blob/main/rustls/src/lib.rs

### Go crypto/tls

The record layer and halfConn design is worth studying. Key observations:

- `halfConn` tracks one direction (in or out): version, cipher, seq number,
  traffic secret. Clean separation of encrypt/decrypt paths.
- `decrypt()` can return a plaintext that overlaps the input (in-place when
  possible).
- `writeRecordLocked()` fragments large payloads across multiple records
  automatically.
- For TLS 1.3, the version field in the record header is frozen at 0x0303
  (TLS 1.2) — the actual version is in the `supported_versions` extension.
- Dynamic record sizing to trade off latency vs. throughput (disabled by
  default in our case — caller decides).

Source: https://github.com/golang/go/blob/master/src/crypto/tls/conn.go  
TLS 1.3 server handshake: https://github.com/golang/go/blob/master/src/crypto/tls/handshake_server_tls13.go

### Sans-IO Pattern

The broader pattern of separating protocol logic from I/O. Python community
coined the term. Rust's webrtc-rs/sansio formalizes it as a trait.

The core insight: a protocol implementation is a state machine that maps
`(state, input_bytes) -> (new_state, output_bytes)`. I/O is not the
protocol's job.

---

## RFC References

All stored locally in `docs/research/rfcs/`.

| File | RFC | Content |
|------|-----|---------|
| `rfc8446-tls13.txt` | RFC 8446 | TLS 1.3 — the whole thing |
| `rfc5869-hkdf.txt` | RFC 5869 | HKDF (HMAC-based Key Derivation) |
| `rfc8439-chacha20-poly1305.txt` | RFC 8439 | ChaCha20-Poly1305 AEAD |
| `rfc7748-x25519-x448.txt` | RFC 7748 | X25519 and X448 key exchange |
| `rfc8032-eddsa.txt` | RFC 8032 | EdDSA (Ed25519) |

Key sections in RFC 8446 to bookmark:

- §2 — Protocol overview, handshake flow diagrams
- §4.1 — Key exchange messages (ClientHello, ServerHello)
- §4.2 — Extensions (key_share, supported_versions, signature_algorithms, etc.)
- §4.4 — Authentication messages (Certificate, CertificateVerify, Finished)
- §5 — **Record protocol** — this is the first thing we build
- §5.1 — Record layer wire format
- §5.2 — Record payload protection (TLSInnerPlaintext, AEAD)
- §5.3 — Per-record nonce construction
- §5.4 — Record padding
- §5.5 — Key usage limits (when to do KeyUpdate)
- §7 — **Cryptographic computations** — HKDF key schedule
- §7.1 — Key schedule (the HKDF ladder)
- §7.3 — Traffic key calculation
- §7.4 — (EC)DHE shared secret calculation
- Appendix A — State machine (client and server)
- Appendix B — Wire format reference (data structures)
- Appendix C — Implementation pitfalls

---

## Architecture

### The Mental Model

```
         Network bytes (TLS records)
               |         ^
         feed  |         | drain
               v         |
         +-----+---------+-----+
         |                     |
         |    Engine (ztls)    |
         |    state machine    |
         |                     |
         +-----+---------+-----+
               |         ^
        read   |         | write
               v         |
         Plaintext application data
```

The engine has no threads, no callbacks, no I/O. It's a struct you poke.

### Layers We'll Build

**Layer 0 — Record framing** (implement first)
- Parse `TLSPlaintext` headers (5 bytes: type + version + length)
- Emit record headers
- No crypto yet — just wire format parsing

**Layer 1 — Record protection** (AEAD encrypt/decrypt)
- `TLSCiphertext` <-> `TLSInnerPlaintext` via AEAD
- Nonce construction (XOR of IV with sequence number, §5.3)
- Sequence number tracking per direction
- Padding stripping (scan from end for non-zero byte to find real ContentType)
- Key usage limit tracking (§5.5 — AES-GCM TX application data stops at `2^24`
  records per key and the wrappers rekey one record before; RX enforces only
  the `u64` sequence wrap)

**Layer 2 — Handshake state machine**
- Client path: ClientHello → (HelloRetryRequest?) → ServerHello →
  EncryptedExtensions → Certificate → CertificateVerify → Finished →
  (client Finished) → Application Data
- Server path: same in reverse
- Transcript hash maintained across handshake messages (§4.4.1)
- Key schedule: derive handshake secrets, then application secrets (§7.1)

**Layer 3 — Application data**
- Encrypt/decrypt application data records using derived traffic keys
- KeyUpdate handling (§4.6.3)

**Layer 4 (optional, separate package) — I/O adapters**
- Wraps engine with `std.net.Stream` or posix fd
- Owns the read/write buffers
- Drives the state machine loop

### Consumer-facing API shape


```zig
// High-level client connection API: caller owns buffers and transport.
var hs: ztls.ClientHandshake = .init(.{
    .keypairs = try .init(keypair),
    .host_name = "example.com",
    .now_sec = std.time.timestamp(),
    .random = random,
    .alpn_protocols = &.{ "h2", "http/1.1" },
    .reassembly = &reassembly, // optional; supports handshake messages spanning records
});

const client_hello_wire = try hs.start(&out);
// write client_hello_wire to the transport, then:
hs.completeWrite();

while (!hs.isConnected()) {
    const ev = try hs.handleRecord(record, &out);
    if (ev == .write) {
        // write ev.write to the transport
        hs.completeWrite();
    }
}

const selected_alpn = hs.selectedAlpnProtocol();
const app_wire = try hs.sendApplicationData(plaintext, &out);

// A split driver's RX task can use this while its TX task drains app_wire.
const receive_event = try hs.receiveRecord(record);

// The TX task acknowledges app_wire only after the transport write completes.
hs.completeWrite();
if (receive_event == .key_update and
    receive_event.key_update == .update_requested)
{
    // Serialize this response before the next application-data TX record.
    const response = try hs.sendKeyUpdate(&out, .update_not_requested);
    // Write response completely to the transport.
    hs.completeWrite();
}

// Low-level record layer remains available for callers that need it.
var rl = hkdf.makeRecordLayer(.{ .aes128_gcm = key }, traffic_secret);
const wire = try rl.encrypt(.application_data, plaintext, &out);
const dec = try rl.decrypt(wire);
```

The state machine owns the transcript, handshake key schedule, and
post-handshake KeyUpdate receive path. It also owns optional caller-backed
handshake reassembly and the pending-write invariant.

`handleRecord` preserves the single-loop API and returns `error.PendingWrite`
while TX remains pending.
Connected drivers can use `receiveRecord` instead. That function mutates RX only
and returns the KeyUpdate request value. The caller serializes any required
response with other TX records.

The state machine still performs no allocation or I/O. Callers provide all
storage and decide how bytes move.

At handshake completion a server can hand the connection's remaining life to a
compact `EstablishedSession` via `ServerHandshake.extractEstablished()` (#115,
#275): 224 bytes on the OpenSSL lane against the handshake engine's 2,144
(1,216 / 3,696 on native; Zig 0.17.1 aarch64-linux, crypto v0.1.1). The
AWS-LC and BoringSSL size-test ceilings are 1,376 / 3,872 and 1,360 / 3,840.
The compact session carries only the
directional traffic record layers, the two application traffic secrets, the
exporter secret, KeyUpdate fragment/counter, peer alert, response obligation,
and TX latch. The connected record paths are shared code (handshake.zig), not
a second engine. Extraction is a move: the handshake engine is consumed
(`.extracted`), its `deinit` stays safe, and pool reuse re-inits it for the
next connection. Tickets are issued before extraction; the kTLS paths stay on
the handshake engine.

A connected client has the same split through
`ClientHandshake.extractEstablished()` (#271): the compact
`EstablishedClientSession` (304 bytes on OpenSSL against the handshake engine's
1,840 after #281; 1,296 / 3,520 on native aarch64 at crypto v0.1.1). The
AWS-LC and BoringSSL size-test ceilings are 1,456 / 3,576 and 1,440 / 3,544.
The compact session carries the
directional traffic layers, both application traffic secrets plus the RFC 8446
§7.5 resumption and exporter secrets, negotiated group, post-handshake
KeyUpdate and NewSessionTicket flood counters, peer alert, response obligation,
TX latch, and a caller-bound post-handshake reassembly slice. The client
connected record path is shared code in `handshake.zig`, so KeyUpdate
responses, rollback, and ticket derivation match the handshake engine.
`deriveSessionTicket` takes the SNI name and selected ALPN explicitly because
the selected ALPN is a slice of the caller's offered list
(`Config.alpn_protocols`), which outlives the record buffer that carried
EncryptedExtensions.

Both roles derive the RFC 8446 §7.5 exporter secret with the application
secrets and retain it through extraction. `exportKeyingMaterial` accepts a
runtime label and optional context. It rejects calls before connection, empty
or oversized labels, and outputs over 255 hash lengths. The context is hashed
before expansion, so the HkdfLabel bound applies only to that hash. RFC 9266
§2 uses `EXPORTER-Channel-Binding`, empty context, and 32 output bytes.

`Certificate.Parsed.singleUriSan` returns the lone borrowed URI SAN or rejects
zero and multiple entries. `validateWorkloadUri` returns a borrowed scheme,
trust-domain, and path view. `matchWorkloadUriPrefix` accepts exact URIs or
whole-path-segment prefixes. The optional `certificate.Policy.verify_leaf`
callback applies caller-owned authorization after chain validation and before
the Certificate message succeeds. Rejection maps to `bad_certificate`.

### Crypto backends

Production crypto can use the audited native backend or a libcrypto-family
backend. OpenSSL/libcrypto is the first concrete implementation target because
the project already has OpenSSL interop and EVP benchmark coverage. AWS-LC
remains a first-class architecture target, not an afterthought hidden behind an
accidental OpenSSL-only design. BoringSSL may be a later backend if its API
differences are worth supporting directly.

The default native backend supplies its declared primitives from `std.crypto`,
in-tree code, and the pinned crypto package's vendored `fastp`/`fastpq` engines
on supported targets (#199). The crypto package records two independent reviews
of its native primitives; the tls integration has a December 2026 audit at
`39b8473` with fixes through `d460811` and a verification pass at `d4cd2f8`.
The only committed native-vs-libcrypto AEAD capture predates crypto v0.1.0; a
local re-measure at `39b8473` showed native faster under load. Its capability
table rejects primitive and handshake paths that lack an implementation. ECDSA
P-256/P-384 signing runs in-tree (#183); ECDSA P-256/P-384/P-521 verification,
P-521 signing, RSA-PSS signing, and ML-DSA call the backend seam (#245).
Timing-safe comparison, secure zeroing, and randomness are acceptable where they
keep the code smaller and do not create backend policy or algorithm agility
divergence. Native ML-DSA signing can reach about 170 KiB of stack (`fastp` up
to 56 KiB; reserve 192 KiB), lazy curve initialisation is a spin wait that is
not fork-safe, affected Intel cores require process-wide speculative store
bypass disablement, and the fastp work pool falls back to `page_allocator`
when all eight slots are busy.

A libcrypto handshake key schedule uses libcrypto SHA-2 (#138). Stdlib SHA-2
selects its code at compile time from the target CPU, so a portable build loses
the SHA extensions. `src/crypto/sha2.zig` runs SHA-256/SHA-384 on libcrypto's
runtime-dispatched code instead. The default native backend uses stdlib SHA-2.
The TLS key schedule composes HMAC (`crypto.hmac`) and HKDF (`src/hkdf.zig`)
over the selected SHA-2 types, so one keying of a secret serves every label
derived from it.

This changes the memory contract. ztls-owned code still does not allocate, does
not import `std.heap`, does not own TLS buffers, and does no I/O. A production
libcrypto-family backend may link libc and may perform backend/provider-owned
allocation during initialization, context setup, provider fetch, or primitive
operation depending on the selected library. On native, the crypto package's
`fastp` engine keeps a process-global pool of eight work slots and falls back
to `std.heap.page_allocator` for a work area of about 70 KiB when all slots are
busy, so not every primitive buffer is caller-owned. That behavior must be
called out honestly and kept behind the crypto backend boundary. Do not
describe OpenSSL EVP/provider paths as no-allocation.

The Sans-I/O boundary is preserved. The backend supplies provider-sensitive
primitive operations: AEAD, classical key exchange, pure ML-KEM for ztls-owned
RFC 10024 hybrid KEX and draft-ietf-tls-mlkem standalone KEX, RSA-PSS signing,
ECDSA P-256/P-384/P-521 verification, P-521 signing, and ML-DSA verification
and signing (#245). ECDSA P-256/P-384 and Ed25519 signing, RSA signature
verification, and Ed25519 verification are in-tree (#183); P-521 signing uses
fastp on every backend. Hashing/HMAC/HKDF may stay
on Zig stdlib unless measurement or provider-policy requirements justify a
facade. The backend does not own sockets, BIOs, trust-store loading,
certificate policy I/O, application buffers, or handshake state-machine
control.

Backend design implications:

- keep ztls key/tag/suite and record APIs stable where possible;
- hide provider-specific details behind ztls-owned crypto facade modules;
- avoid libssl in core; use primitive libcrypto-family APIs for AEAD, KEX, and
  signatures;
- accept and document backend-owned libc/provider allocation for production
  backends instead of pretending OpenSSL-compatible EVP is allocation-free;
- keep OpenSSL interop and EVP/libssl benchmark rows as compatibility and
  performance floors;
- route post-quantum evolution through provider-backed KEX/signature mechanisms
  where the backend supports them, while ztls handles TLS negotiation and
  transcript semantics.

X.509 validation uses caller-owned policy: `Policy.bundle` anchors the parsed
chain to a trust root, `Policy.now_sec` checks validity periods, and
`Policy.host_name` verifies the leaf SAN/CN. Loading OS trust stores remains a
caller/wrapper responsibility because ztls library code does no I/O.

---

## Testing Strategy

### Philosophy

Tests cite the RFC section they're validating. No test without a spec reference.
Every error path is tested. Fuzzing is not optional.

### Unit Tests

- Record layer: parse/emit round-trips, length edge cases, truncated input,
  oversized records. Cite §5.1.
- AEAD: encrypt/decrypt, bad auth tag, nonce reuse detection. Wycheproof
  boundary vectors validate ztls's libcrypto call shape: AAD, nonce, tag, and
  authentication-failure propagation.
- Key schedule: derive expected secrets against RFC 8448 where available and
  independent vectors where RFC 8448 has no trace (e.g. SHA-384 suite support).
- Handshake parsing: valid and malformed messages for every handshake type.
- Fuzz targets: parser/state-machine byte surfaces (`server_hello.parse`,
  Certificate parsing, CertificateVerify verification, HandshakeReader,
  decrypted processFlight) must reject arbitrary bytes without panics. Run
  `just fuzz` on Linux and inspect its output for failures.

### Integration Tests

- Client + server in the same process, connected via an in-memory pipe.
  Full handshake, application data exchange, clean close.
- Client talking to `openssl s_server`. Server accepting from `openssl s_client`.
  These are the ground truth implementations.
- Negative tests: wrong Finished MAC, replayed nonce, bad cert signature.
  Engine must produce the correct alert.

### Conformance / Industry Test Suites

- **tlsfuzzer** (https://github.com/tlsfuzzer/tlsfuzzer) — RFC conformance and
  protocol fuzzer. Runs Python scripts against a live server. The active TLS 1.3
  suite lives in `conformance/` and runs from the root with
  `just conformance/tlsfuzzer`.
- **TLS-Anvil** (https://github.com/tls-attacker/TLS-Anvil) — RFC-based client
  and server tests for TLS 1.3. Java/JUnit based. Useful for broad ongoing
  matrix coverage across HRR, PSK/resumption, 0-RTT, client authentication, and
  post-handshake behavior.
- **Wycheproof** (https://github.com/C2SP/wycheproof) — integration vectors at
  the libcrypto boundary (AEAD tag/AAD/nonce handling, X25519 identity-element
  rejection, ECDSA DER verification), not proof that ztls implements primitive
  crypto. Boundary smoke vectors run with `zig build test`.
- **bettertls** (https://github.com/Netflix/bettertls) — name constraints and
  path-building correctness for certificate validation. A bettertls inventory is maintained in
  `docs/research/bettertls.md`.

### Benchmarks

See `docs/research/PERFORMANCE.md` for the benchmark methodology and prior-art notes.

## Open Questions

1. ~~**libcrypto vs zig stdlib crypto**~~ — resolved: production crypto uses the
   libcrypto family. OpenSSL/libcrypto is the first concrete target; AWS-LC
   remains first-class in the architecture. The default native `std.crypto`
   backend belongs to #199, with support limited to its capability table.

2. **Internal buffer ownership**: Does the engine own its staging buffers
   (caller allocates, engine holds slice), or does the caller pass a fresh
   buffer on every call? BearSSL does the former. Probably right.

3. ~~**0-RTT scope**~~ — settled boundary: replay and anti-replay policy remain
   caller-owned. Server-issued v1 tickets do not advertise `early_data`; see
   `PRODUCTION_READINESS.md` for the current implementation status and gaps.

4. ~~**Session tickets / PSK resumption**~~ — settled shape: ticket identities,
   persistence, expiration, rotation, replay policy, and client-auth continuity
   remain caller-owned; ztls owns allocation-free protocol derivation and wire
   state. See `PRODUCTION_READINESS.md` for status.

5. **Certificate validation**: Full X.509 path validation remains caller-policy
   driven. libcrypto-family backends may provide signature primitives and future
   provider-backed signature algorithms, but ztls/wrappers still own trust bundle
   provisioning, hostname policy, and any OS trust-store I/O.

6. **SNI and ALPN shape**: SNI should seed hostname verification by default.
   ALPN should use caller-owned offered protocol slices, validate the server's
   EncryptedExtensions selection against the offered list, and copy the selected
   protocol into handshake state so the result does not borrow the decrypted
   record buffer.
