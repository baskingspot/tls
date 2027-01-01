+++
title = "tls"
+++

TLS 1.3 in Zig: a sans-I/O engine over caller-owned buffers, with blocking, nonblocking, and kTLS integrations.

The engine does the protocol: you feed it the bytes you read off the wire, and
it hands back the bytes to write. The socket, the event loop, and the buffers
stay yours. `tls_std`, `tls_nonblocking`, and `tls_ktls` are opt-in integrations
that put the engine on a transport; the core opens no socket.

Production readiness is tracked per commit in
[`PRODUCTION_READINESS.md`](https://github.com/baskingspot/tls/blob/main/PRODUCTION_READINESS.md).
Releases are tagged, so pin a version and read the docs at that tag.

**The default `native` backend is production-supported.** Its primitives have
two independent reviews at refs `3527720` and `0c7fc5a`, and the `tls`
integration was audited at `39b8473` with fixes through `d460811` and a
verification pass at `d4cd2f8`. Native runs in the x86_64 and aarch64 Linux CI
lanes, the scheduled TLS-Anvil client and server workflows, tlsfuzzer, and the
native fuzz job. See `PRODUCTION_READINESS.md` for the current run records and
the remaining limits. Selecting a libcrypto backend does not move ECDSA
P-256/P-384 or Ed25519 signing, RSA or Ed25519 verification, or P-521 signing
out of tree.

Native compiles vendored `fastp` and `fastpq` C and assembly on supported
targets. ML-DSA signing can reach about 170 KiB of stack and `fastp` up to
56 KiB; reserve 192 KiB per signing thread. Lazy curve initialisation is a spin
wait that is not fork-safe, and affected Intel cores require process-wide
speculative store bypass disablement. The fastp work pool falls back to
`page_allocator` when all eight slots are busy, so not every primitive buffer is
caller-owned.

Native does not support encrypted PEM. A native server needs an ECDSA
P-256/P-384 (or P-521 where the compiled fastp engine backs it), Ed25519,
ML-DSA, or RSA credential. Native loads Ed25519 keys,
verifies Ed25519 chain signatures, and signs and verifies Ed25519
CertificateVerify. It loads ML-DSA keys from a seed-only PKCS#8 and signs and
verifies ML-DSA CertificateVerify, hedging with the entropy seam. It loads RSA
private keys and signs RSA-PSS CertificateVerify.

- [Why this exists](#why-this-exists): when to reach for it, when to use something mature instead, and what the engine and libcrypto each do.
- [Supported surface](#supported-surface): what CI exercises, what the caller owns, and what is out of scope.
- [The buffer model](#the-buffer-model): the engine owns the protocol, you own every buffer, and `RecordBuffer` frames a byte stream into records.
- [The drive loop](#the-drive-loop): working client and server code, the `pending_write` interlock, close semantics, and peer alerts.
- [Credentials and negotiation](#credentials-and-negotiation): server credentials, external PSKs, certificate policy, tickets, SNI, ALPN, and the RFC 10024 hybrid groups.
- [Integrations](#integrations): blocking streams, epoll, io_uring, and kTLS.
- [C ABI](#c-abi): the partial, client-only C surface.
- [Performance](#performance): the headline row, the three captures, and where it loses.
- [Limits](#limits): what the engine does not do.

The [API reference](api/) documents every public declaration.

# Getting started

## Install

```sh
zig fetch --save https://baskingspot.dev/tls/v0.13.0.tar.gz
```

Add the module to your build:

```zig
const tls = b.dependency("tls", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tls", tls.module("tls"));
```

The same dependency exposes the integration modules. The import name is yours to
choose:

| Module     | Requirement                                      |
| ---------- | ------------------------------------------------ |
| `tls`      | Zig 0.17                                         |
| `tls_std`  | Zig 0.17                                         |
| `tls_nonblocking` | Zig 0.17, caller-driven server transport          |
| `tls_ktls` | Zig 0.17 on Linux                                |

The default `native` backend uses `std.crypto` and in-tree primitives. It needs
no libcrypto headers, library, or `pkg-config`. Native verifies RSA PKCS#1 v1.5
certificate-chain signatures and RSA-PSS CertificateVerify with
SHA-256/384/512, signs RSA-PSS CertificateVerify, supports P-521/SHA-512 where
the compiled fastp engine backs it, and signs and verifies ML-DSA-44/65/87. It
loads unencrypted P-256/P-384 PKCS#8 and SEC1 keys, RSA private keys, plus
Ed25519 and ML-DSA seeds from PKCS#8.

For a production build, set `.crypto = .openssl` or `.crypto = .@"aws-lc"` in
`b.dependency`. The corresponding root build flags are `-Dcrypto=openssl` and
`-Dcrypto=aws-lc`.

Use `.crypto = .auto` for libcrypto header detection. Set `.crypto = .boringssl`
to name BoringSSL explicitly. The corresponding root build flags are
`-Dcrypto=auto` and `-Dcrypto=boringssl`. Libcrypto builds use `PKG_CONFIG_PATH`
to find the headers and library.

Add `.@"crypto-approved-only" = true` to negotiate only approved algorithms on
OpenSSL or AWS-LC. It is an algorithm policy, not a FIPS validation claim.
Native rejects that combination with a compile error.

The integration directories keep standalone manifests for in-tree development.
External consumers depend only on the root package, which builds with Zig 0.17.

## Read the examples

To start from running code, these examples are built and run in CI:

- [`examples/in_memory_handshake.zig`](https://github.com/baskingspot/tls/blob/main/examples/in_memory_handshake.zig): both engines in one process, no sockets. Read this first: it shows the full 1-RTT handshake and application data in both directions.
- [`examples/tcp_loopback.zig`](https://github.com/baskingspot/tls/blob/main/examples/tcp_loopback.zig): client and server over `std.net.Stream` on loopback.
- [`examples/epoll_pingpong.zig`](https://github.com/baskingspot/tls/blob/main/examples/epoll_pingpong.zig): non-blocking Linux epoll client/server ping-pong.
- [`examples/iouring_pingpong.zig`](https://github.com/baskingspot/tls/blob/main/examples/iouring_pingpong.zig): Linux io_uring client/server ping-pong.
- [`integrations/tls-ktls/examples/ktls_pingpong.zig`](https://github.com/baskingspot/tls/blob/main/integrations/tls-ktls/examples/ktls_pingpong.zig): Linux userspace handshake followed by kernel TX/RX, live KeyUpdate, and explicit close alerts.

Run them from the dev shell:

```sh
just examples-ci
just integrations/tls-ktls/ci
```

These commands use the default native backend. The default shell also supplies
OpenSSL for explicit libcrypto builds and interop peers. The `aws-lc` dev shell
supplies AWS-LC headers and libraries. The `boringssl` dev shell supplies
BoringSSL. Pass `-Dcrypto=auto` to detect the family from the shell's headers.
Pass `-Dcrypto=aws-lc` or `-Dcrypto=boringssl` to name either backend.

`just examples-ci` builds and runs the core paths. The integration gate runs the packaged examples and tests. When this page and the examples disagree, the examples are right.

# Why this exists

A TLS library that owns its sockets owns your I/O model too. OpenSSL wants its
BIOs. A language-native library wants a blocking stream, or its own async
runtime, or a callback shape it defines. Pull one in and its assumptions about
how bytes move become your assumptions.

That works until you are writing an io_uring server, or running a custom event
loop, or accounting for every allocation. Then a library that owns its sockets
fights you, and you spend the time wrapping and shimming a design that assumed
it was in charge.

Sans-I/O separates the protocol from the transport. You give the engine the
bytes that came off the wire. It tells you what to send back and hands you the
decrypted application data. It never touches a socket, never blocks, and has no
thread of its own.

rustls showed this model works in production. The difference here is memory: the
engine never calls an allocator.

## When to use it

- You own your I/O and want to keep owning it: epoll, io_uring, a green-thread
  scheduler, an in-memory test harness. The engine has no opinion about how you
  run.
- You care where memory comes from. The engine holds no heap state. You give it
  buffers and it uses those, so memory behavior is something to reason about
  rather than profile after the fact.
- You are on Zig and want TLS without a libcrypto dependency in the default build; the default native build still compiles the crypto package's vendored fastp/fastpq C and assembly.
- You want TLS 1.3 and nothing else. No 1.2 downgrade path, no DTLS, no Windows
  portability layer.

On the default native backend, reserve at least 192 KiB of stack for a thread
that may sign ML-DSA (fastp uses up to 56 KiB), account for the non-fork-safe
lazy curve initialisation and speculative-store-bypass caller requirement, and
do not assume every primitive buffer is caller-owned because the fastp work pool
falls back to `page_allocator`.

## Why trust it

The evidence sits in
[`PRODUCTION_READINESS.md`](https://github.com/baskingspot/tls/blob/main/PRODUCTION_READINESS.md)
and is recorded per commit. The protocol is checked against RFC 8448 vectors,
Wycheproof boundary vectors, OpenSSL interop in both directions, and the
TLS-Anvil and tlsfuzzer conformance suites. The parser, record-decrypt, stateful
handshake, and differential X.509 surfaces are fuzzed; the scheduled native lane
is a subset and omits the stateful handshake, differential chain, and
name-constraints/SAN targets, and the scheduled fuzz workflow was red from
2026-12-06 through 2026-12-20 on an oracle budget bug fixed in `68f926d` (a
green dispatched run is still pending). A merge runs three crypto
backends (OpenSSL, AWS-LC, BoringSSL), four transport examples, the C ABI
example, a distribution smoke test, and valgrind.

Third-party audit status, and the December 2026 independent review record, are
stated in [`SECURITY.md`](https://github.com/baskingspot/tls/blob/main/SECURITY.md)
and [`PRODUCTION_READINESS.md`](https://github.com/baskingspot/tls/blob/main/PRODUCTION_READINESS.md).

## Where the work happens

The engine never calls an allocator. You hand it buffers, it uses those buffers,
and that is all the memory its own code touches. Explicit libcrypto backends
allocate during setup and inside their own routines. The default native backend
also leaves not every primitive buffer caller-owned: crypto v0.1.1's fastp
engine keeps a process-global pool of eight work slots and falls back to
`page_allocator` for about 70 KiB when all slots are busy. The engine's own code,
the parsing, framing, transcript, and record sequencing, allocates nothing on
every backend.

The protocol path is Zig. AEAD, ECDHE, SHA-2, in-tree key exchange, and ML-KEM use
`std.crypto`, in-tree code, and the crypto package's fastp/fastpq engines, or
libcrypto when an explicit libcrypto backend is selected. ECDSA P-256/SHA-256,
P-384/SHA-384, and (where the compiled fastp engine backs it) P-521/SHA-512
verification for CertificateVerify and certificate chains routes through the
selected backend (`p256_nistz`/`fastp` on native, `EVP_DigestVerify` on
libcrypto). RSA PSS/PKCS#1 v1.5 verification and Ed25519 verification run
in-tree on every backend. ECDSA P-256/P-384 signing runs in-tree (std.crypto on
libcrypto builds; std.crypto/p256_nistz for P-256 and fastp for P-384 on
native); P-521 signing uses fastp on every backend; Ed25519 signs in-tree.
ML-DSA verification and signing use the selected backend's implementation. The
library also compiles vendored C and assembly from `baskingspot/crypto` v0.1.1
(`fastp` for P-384/P-521 and `fastpq` for ML-KEM/ML-DSA on supported targets);
the partial C ABI and its example are not the only C source in a build.

# Supported surface

The engine owns protocol state, record framing, encryption, transcript hashing,
alerts, and key updates over caller-owned buffers. You own transport I/O, the
buffers, and the drive loop. Both client and server roles are implemented.

**Supported** means it is exercised in CI. **Partial** means the engine side is
proven and part of the contract belongs to the caller. **Out of scope** means it
is not coming.

| Feature                                  | Status       | Notes                                                                                                               |
| ---------------------------------------- | ------------ | ------------------------------------------------------------------------------------------------------------------- |
| TLS 1.3 handshake, 1-RTT                 | Supported    | Client and server roles                                                                                             |
| TLS 1.2 fallback                         | Out of scope | No downgrade target, by design                                                                                      |
| DTLS                                     | Out of scope |                                                                                                                     |
| Cipher suites                            | Supported    | AES-128-GCM, AES-256-GCM, ChaCha20-Poly1305                                                                         |
| Key exchange: X25519, P-256              | Supported    | ECDHE                                                                                                               |
| Key exchange: P-384                      | Supported    | Opt-in; bidirectional OpenSSL 3.6 interop on every non-FIPS backend                                                 |
| Post-quantum: RFC 10024 hybrid groups    | Supported    | X25519MLKEM768 by default on both roles, plus SecP256r1MLKEM768 and SecP384r1MLKEM1024; OpenSSL-interoperable, upstream tlsfuzzer matrix |
| Server certificate auth                  | Supported    | Hostname verification, chain validation, leaf policy, and self-signed leaf fingerprints                             |
| Certificate signatures                   | Supported    | ECDSA P-256/P-384 (P-521 where the compiled fastp engine backs it), RSA PKCS#1 v1.5, RSA-PSS, Ed25519, and ML-DSA-44/65/87; ML-DSA verification and signing use the selected backend; trust-store loaders install ML-DSA and RSASSA-PSS-signed roots   |
| Client certificate auth                  | Supported    | Both roles, EKU and KU enforcement, self-signed leaf fingerprints, OpenSSL interop                                 |
| Record size limit (RFC 8449)             | Partial      | ClientHello/EncryptedExtensions negotiation, inbound/outbound limits, server-flight and client second-flight fragmentation, and client post-handshake reassembly when the caller binds a buffer; no third-party RFC 8449 peer interop is gated |
| External PSK                             | Supported    | `startWithExternalPsk`, `psk_dhe_ke`, no certificates or early data; provisioning is a caller obligation           |
| Session resumption (PSK)                 | Partial      | Ticket persistence, expiry, rotation, replay rejection, and SNI partitioning are caller obligations; a ticket binds to the full configured reference identity including address literals, and a ticket split across records needs caller-backed reassembly storage |
| 0-RTT early data                         | Partial      | Offer, accept, reject are proven; accept is gated on the ticket's exact cipher suite, ALPN, and first identity; anti-replay is the caller's, and the engine default is disabled |
| HelloRetryRequest                        | Supported    | Both roles; forced-HRR OpenSSL interop in both directions runs in CI                                          |
| KeyUpdate                                | Supported    | Both directions, both roles                                                                                         |
| Application data, alerts, `close_notify` | Supported    |                                                                                                                     |
| kTLS offload                             | Supported    | Linux only; key export and kernel data plane                                                                        |
| Windows                                  | Out of scope | Linux and macOS only                                                                                                |

Select crypto primitives at build time:

| Backend   | Selection and support                                      |
| --------- | ---------------------------------------------------------- |
| Native    | Default. `std.crypto`, in-tree code, and vendored fastp/fastpq, with no libcrypto |
| OpenSSL   | `-Dcrypto=openssl`. Explicit libcrypto                      |
| AWS-LC    | `-Dcrypto=aws-lc`. Explicit libcrypto                       |
| BoringSSL | `-Dcrypto=boringssl`. Explicit libcrypto                    |
| Auto      | `-Dcrypto=auto`. Detect the family from the selected headers |

Native supports X25519, P-256/P-384, ECDSA P-256/P-384 (and P-521/SHA-512
where the compiled fastp engine backs it), Ed25519 chain signatures, RSA
PKCS#1 v1.5 chain signatures and RSA-PSS CertificateVerify signing and
verification with SHA-256/384/512, ML-DSA-44/65/87 chain signatures and
CertificateVerify, all three RFC 10024 hybrid groups, and both standalone
ML-KEM groups. It loads unencrypted P-256/P-384 PKCS#8 and SEC1 keys, RSA
private keys, Ed25519 seeds from PKCS#8, and ML-DSA seeds from a seed-only
PKCS#8; encrypted PEM remains unsupported. P-521/SHA-512 has OpenSSL interop
coverage in both directions, a tlsfuzzer server handshake, native TLS-Anvil
server coverage with the `p521` credential, and client TLS-Anvil coverage:
the patched client certificate derivation selects P-521 leaf chains whenever
the client offers `ECDSA_SHA512` (run `51863209990` at `404ec40`, 437/437 with
92 passed, 6 expected DSA-root failures, 0 unexpected). The crypto package's
Memcheck suite runs fastp P-384/P-521 deterministic signing on aarch64 generic
NEON and x86_64 portable C plus forced MULX/AVX2 fields; IFMA/AVX-512 assembly
variants are outside it.
P-521 certificate signatures use SHA-512 only.

The symbol prefix is a packaging choice, not an aws-lc default: nixpkgs
enables it (`symbolPrefix = "AWS_LC"`, nixpkgs 5.14 and later), while
distribution builds such as Wolfi's ship the library unprefixed. Zig's
translate-c cannot evaluate the prefixed header's `BORINGSSL_ADD_PREFIX`
aliases, and defining `BORINGSSL_PREFIX` on the command line fails the same
way. Under nixpkgs, build the unprefixed variant for the dependency,
`aws-lc.override { symbolPrefix = null; }`; the package still installs
`libcrypto-awslc.so`, which tls resolves through pkg-config.

All three RFC 10024 groups use the selected backend's pure ML-KEM with
engine-owned hybrid composition. Approved-only builds do
not advertise them: FIPS 203 approves ML-KEM, but the RFC 10024 composition is
this library's own construction. `-Dcrypto-approved-only=true` narrows
negotiation to approved algorithms for OpenSSL or AWS-LC builds, selected
explicitly or through `auto`.
Native rejects that combination. The flag is not a validation: several
operations run outside the linked module, including ECDSA and Ed25519 signing,
RSA and Ed25519 verification, non-TLS ECDSA verification, the key schedule,
ticket sealing, and P-521 signing; `PRODUCTION_READINESS.md` lists the complete
set. A BoGo conformance runner is deferred.

## Before the first handshake

A provider can defer setup of its random number generator until the first
operation that needs it. On AWS-LC, the first hybrid key share can pay that
cost. If first-request latency matters, call this once at startup, after
provider configuration and before the first connection:

```zig
try tls.warmCrypto();
```

This optional call uses `crypto.rng.warm()` from the exact `crypto` package
that TLS links. You need no second dependency. Each call draws and discards
one byte on OpenSSL, AWS-LC and BoringSSL. Native does nothing.

A successful call does not test the handshake. OpenSSL, for example, uses
separate public and private generators. This call uses the public one.

A provider can still initialize per-thread state or reseed after a fork.
In a prefork server, make the call in each worker after the fork. A reported
failure returns `error.LibcryptoFailed`. Some providers abort internally
instead. The call does not supply the random bytes for either Hello message.

# The buffer model

The engine is a pure TLS 1.3 state machine. You supply the bytes, the buffers, the transport I/O, and the drive loop. Protocol code allocates no memory; production crypto backends can allocate inside provider operations.

## Mental model

```
     Network bytes (TLS records)
           |         ^
     feed  |         | drain
           v         |
     +-----+---------+-----+
     |                     |
     |    Engine (tls)     |
     |    state machine    |
     |                     |
     +-----+---------+-----+
           |         ^
    read   |         | write
           v         |
     Plaintext application data
```

The engine owns the TLS protocol: framing, encryption, transcript hashing, alerts, and key ratcheting. The caller owns all buffers, all transport I/O, and the drive loop that moves bytes between the two.

## Buffer ownership

- **Caller owns every buffer.** The engine holds no heap state and never allocates.
- **`out`**: caller-provided scratch for records the engine emits (ClientHello, Finished, app data, alerts).
- **`storage`**: caller-provided backing for `RecordBuffer`, which turns a byte stream into whole records.
- **Records are decrypted in place.** `RecordBuffer.next()` returns a mutable slice into `storage`. Hand it to `handleRecord`, which may mutate it during decryption. The slice is valid only until the next `next()` or `writable()` call.
- **Application data** returned in `Event.application_data` is a slice into that same record buffer. Copy it before the next engine call if you need it longer.

## Frame records with `RecordBuffer`

Transports deliver bytes; the engine consumes complete TLS records. `RecordBuffer` bridges the gap.

```zig
var storage: [tls.RecordBuffer.recommended_storage]u8 = undefined;
var rb: tls.RecordBuffer = .init(&storage);

// Read transport bytes into the free region.
const n = try stream.read(rb.writable());
if (n == 0) return error.PeerClosed;
rb.advance(n);

// Pull whole records and feed them to the engine.
while (try rb.next()) |record| {
    const ev = try hs.handleRecord(record, &out);
    // ... handle event
}
```

- `writable()` compacts unconsumed bytes to the front, then returns the largest contiguous free region.
- `advance(n)` reports how many bytes were written.
- `next()` returns `null` until a full record is buffered. No partial record is ever handed out.
- `recommended_storage = 2 * min_storage` (about 33 KiB). This fits a partial record plus a full one, so a read that straddles a boundary still makes progress.

## Buffer sizing

| Purpose              | Public type or bound           | Capacity contract                        |
| -------------------- | ------------------------------ | ---------------------------------------- |
| Client output        | `ClientHandshake.OutBuffer`    | Holds one maximum wire record.           |
| Server output        | `ServerHandshake.OutBuffer`    | Holds one maximum wire record.           |
| Server flight        | `ServerHandshake.FlightBuffer` | Holds one authenticated server flight.   |
| Stream input         | `RecordBuffer.Storage`         | Uses `RecordBuffer.recommended_storage`. |
| Minimum stream input | `RecordBuffer.MinStorage`      | Holds one maximum wire record.           |

Use the public buffer types unless the application needs custom storage. Smaller custom slices can return `error.BufferTooShort`.

# The drive loop

Every connection follows the same pattern, whether client or server:

1. **Emit** — call an engine method that produces bytes (`start`, `handleRecord`, `sendApplicationData`).
2. **Write** — send those bytes to the transport.
3. **Acknowledge** — call `completeWrite()` to tell the engine the bytes were sent.
4. **Read** — pull more bytes from the transport into `RecordBuffer`.
5. **Repeat** until connected, then keep repeating for application data.

## Client drive loop

```zig
var out: tls.ClientHandshake.OutBuffer = .empty;
var storage: tls.RecordBuffer.Storage = .empty;
var rb: tls.RecordBuffer = .init(&storage.buffer);

var random: tls.Random = undefined;
std.crypto.random.bytes(&random.data);

var hs: tls.ClientHandshake = .init(.{
    .keypairs = try .init(keypair),
    .host_name = "example.com",
    .now_sec = std.time.timestamp(),
    .random = random,
});

try stream.writeAll(try hs.start(&out.buffer));
hs.completeWrite();

while (!hs.isConnected()) {
    const n = try stream.read(rb.writable());
    if (n == 0) return error.ServerClosed;
    rb.advance(n);
    while (try rb.next()) |record| switch (try hs.handleRecord(record, &out.buffer)) {
        .write => |w| {
            try stream.writeAll(w);
            hs.completeWrite();
        },
        .application_data, .closed => return error.UnexpectedDuringHandshake,
        .none => {},
    };
}
```

## Server drive loop

The server loop is identical in shape, with two differences:

1. `ServerHandshake.Config` carries the ServerHello random up front.
2. Server credentials are configured before the ClientHello arrives, and `sendServerFlightBuffered` sends the authenticated server flight after ServerHello is written.

```zig
var random: tls.Random = undefined;
std.crypto.random.bytes(&random.data);
var hs: tls.ServerHandshake = .init(.{
    .alpn_protocols = &.{"h2"},
}, .{
    .keypairs = try .init(server_keypair),
    .random = random,
});

var signer: tls.signature.PrivateKey = try .fromP256Scalar(scalar[0..32]);
defer signer.deinit();
try hs.setCredentials(&.{cert_der}, signer.signer());

var out: tls.ServerHandshake.OutBuffer = .empty;
var flight: tls.ServerHandshake.FlightBuffer = .empty;
var storage: tls.RecordBuffer.Storage = .empty;
var rb: tls.RecordBuffer = .init(&storage.buffer);

while (!hs.isConnected()) {
    const n = try stream.read(rb.writable());
    if (n == 0) return error.ClientClosed;
    rb.advance(n);
    while (try rb.next()) |record| {
        switch (try hs.handleRecord(record, &out.buffer)) {
            .write => |w| {
                try stream.writeAll(w);
                hs.completeWrite();
                if (try hs.sendServerFlightBuffered(&flight)) |flight_bytes| {
                    try stream.writeAll(flight_bytes);
                    hs.completeWrite();
                }
            },
            .none => {},
            .application_data, .closed => return error.UnexpectedDuringHandshake,
        }
        if (hs.isConnected()) break;
    }
}
```

Break out as soon as client Finished makes the server connected. Any later
record already in `rb` remains buffered; this gives post-handshake work such as
a `NewSessionTicket` write priority over coalesced application data.

## The `pending_write` interlock

Every engine method that produces bytes sets an internal `pending_write` flag. The next engine call returns `error.PendingWrite` until `completeWrite()` clears the flag.

This prevents a silent desync: if the caller drops a write (kernel buffer full, async task cancelled, early return), the engine would otherwise advance its sequence numbers while the peer never saw the record. `pending_write` forces the caller to acknowledge every emitted record before the state machine moves on.

Rules:

- Call `completeWrite()` **immediately after** the bytes are written to the transport.
- Never call two engine send-methods in a row without `completeWrite()` between them.
- In async code, `completeWrite()` belongs in the write-completion callback.

For blocking transports:

```zig
try stream.writeAll(record);
hs.completeWrite();
```

For non-blocking transports, use `tls.Outbox` to own the unsent tail and call
`completeWrite()` only after the full TLS record drains:

```zig
const Sender = struct {
    fd: std.posix.fd_t,

    pub fn write(self: Sender, bytes: []const u8) !usize {
        return std.posix.send(self.fd, bytes, 0) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => return err,
        };
    }
};

var outbox: tls.Outbox = .init;
const sender: Sender = .{ .fd = fd };
const result = try outbox.send(&hs, record, sender);

// Later, when the fd is writable again:
const next_result = try outbox.flush(&hs, sender);
```

`FlushResult.drained` means the record fully drained and `completeWrite()` was
called; `FlushResult.pending` means bytes remain queued and the caller should
retry `flush` when the transport is writable again.

```zig
_ = result;
_ = next_result;
```

`Outbox` borrows the queued record slice, so the output buffer that produced the
record must stay alive and unchanged until `outbox.writeBlocked()` is false. The
writer contract is small: `write(bytes)` returns the number of
bytes accepted, and `0` means no progress / would-block. While an outbox owns a
record, do not call `completeWrite()` manually; the outbox does that after a full
record drain. The writer must not call back into the engine.

## Event union

`handleRecord` returns an `Event`:

| Variant              | Meaning                                    | When it occurs                             |
| -------------------- | ------------------------------------------ | ------------------------------------------ |
| `.write: []const u8` | A record that must be sent to the peer     | Client Finished, KeyUpdate response        |
| `.application_data`  | Decrypted plaintext from the peer          | Connected phase only                       |
| `.none`              | Nothing to send; state advanced internally | ChangeCipherSpec discarded, flight partial |
| `.closed`            | Peer sent `close_notify`                   | Any phase                                  |

`.application_data` during the handshake is an error (`UnexpectedDuringHandshake`) because application data must not arrive before the handshake completes.

## Close semantics

A clean close is a bidirectional `close_notify` alert exchange (RFC 8446 §6.1). Send one when you're done:

```zig
const rec = try engine.sendAlert(.close_notify, &out);
try stream.writeAll(rec);
engine.completeWrite();
```

When the peer sends `close_notify`, `handleRecord` returns `.closed`. Receiving `.closed` does not automatically send a `close_notify` back — the caller decides whether to half-close, reply in kind, or drop the connection.

The engine does not record that either side closed. After `.closed`, give it no more records: RFC 8446 §6.1 requires that you ignore data received after a closure alert. After you send `close_notify`, send no more application data. The `tls_std`, `tls_nonblocking`, and `tls_ktls` integrations enforce both rules.

Fatal alerts (`decode_error`, `unexpected_message`, etc.) are sent the same way but always at fatal level:

```zig
const rec = try engine.sendAlert(.decode_error, &out);
try stream.writeAll(rec);
// don't call completeWrite; treat the connection as dead
```

Before the handshake is encrypted (`.wait_ch` state), `sendAlert` emits a plaintext alert record. Once handshake keys are installed, all alerts are encrypted.

## Peer alert diagnostics

When the peer sends a non-close_notify alert — a fatal error alert, or a warning-level `user_canceled` — `handleRecord` returns `error.PeerAlert` (RFC 8446 §6.2). The engine retains the exact level and description so you can log it:

```zig
_ = engine.handleRecord(record, &out) catch |err| switch (err) {
    error.PeerAlert => {
        if (engine.lastPeerAlert()) |peer_alert| {
            // Level/Description are non-exhaustive: unknown codes are legal
            // on the wire, so tagName can return null. Fall back to the code.
            const level_name = std.enums.tagName(tls.alert.Level, peer_alert.level)
                orelse "unknown";
            const desc_name = std.enums.tagName(tls.alert.Description, peer_alert.description)
                orelse "unknown";
            // e.g. "peer alert: fatal(2)/handshake_failure(40)"
            std.log.err("peer alert: {s}({d})/{s}({d})", .{
                level_name,
                @intFromEnum(peer_alert.level),
                desc_name,
                @intFromEnum(peer_alert.description),
            });
        }
        return err; // the connection is dead
    },
    else => return err,
};
```

`lastPeerAlert()` returns null until the first peer alert; a later peer alert replaces an earlier one, while `close_notify` (§6.1) and malformed records leave it unchanged, and reinitialization clears it. Do not use `@tagName` directly on these values — unknown codes would panic. The engine still returns `error.PeerAlert`; only the detail is new.

# Credentials and negotiation

## Server credentials

Unlike the client, which only needs a certificate policy, the server must send a certificate chain and sign the `CertificateVerify` message. Configure that before processing the ClientHello:

```zig
var signer: tls.signature.PrivateKey = try .fromP256Scalar(scalar[0..32]);
defer signer.deinit();
// RFC 6979 deterministic nonces (baskingspot/tls#82): reproducible
// CertificateVerify bytes for seeded test harnesses on every backend.
// signer.nonce_mode = .deterministic;
try server.setCredentials(&.{leaf_cert_der}, signer.signer());
```

The certificate chain is a DER slice list in leaf-first order. `sendServerFlightBuffered` uses the configured credentials, owns the authenticated-flight one-shot latch, and returns `null` if there is no server flight to send.

```zig
var flight: tls.ServerHandshake.FlightBuffer = .empty;
if (try server.sendServerFlightBuffered(&flight)) |flight_bytes| {
    try stream.writeAll(flight_bytes);
    server.completeWrite();
}
```

`sendAuthenticatedFlight` remains available as a lower-level escape hatch. Use up-front `setCredentials` plus `sendServerFlightBuffered` for new callers. On PSK resumption these methods automatically omit Certificate and CertificateVerify. `PrivateKey.deinit()` zeroes key material through the selected backend.

## External PSKs

Use an external PSK when provisioning installs the same high-entropy secret on both endpoints. Use certificates when an endpoint must authenticate a name through a trust anchor. A PSK does not turn a password into a safe credential: RFC 8446 §2.2 permits offline guessing from the binder.

Call `startWithExternalPsk` with the provisioned identity, key, and cipher suite. The identity must be non-empty. The key must contain at least 16 bytes (RFC 9257 §6). Keep the identity and key alive until the handshake ends. The suite selects the binder hash, and a PSK is bound to that one hash. The server skips an entry no offered suite can use, and a default server prefers `TLS_AES_128_GCM_SHA256`, so a SHA-384 PSK completes only against a server configured with `supportSuites(&.{.aes_256_gcm_sha384})`. Without that, the offer falls through to the certificate path and fails when the server has no credentials.

```zig
const record = try client.startWithExternalPsk(
    identity,
    psk,
    .aes_128_gcm_sha256,
    &out,
);
```

The offer has an obfuscated ticket age of zero, only `psk_dhe_ke`, and no early data. Call `offerAlpn()` before this method if the application negotiates ALPN.

Configure `ServerHandshake.Config.psk_lookup` to return the same identity and key with `.kind = .external`. `PskEntry.init` selects `.resumption` for ticket lookups. A selected PSK needs no `setCredentials` call. The server sends EncryptedExtensions and Finished without Certificate or CertificateVerify. If the lookup returns null, the server can continue with configured certificate credentials. That fallback accepts a client with a certificate or with none, so a server that must accept only PSK clients configures no credentials, or checks `isResumed()` after the handshake.

Leave the client `bundle` null and `insecure_no_chain_anchor` false when the connection requires PSK authentication. Certificate fallback then fails with `error.MissingTrustAnchor`. Configure a trust bundle only when certificate fallback is acceptable.

NVMe/TCP uses this shape: TLS 1.3, an external PSK, identity version 0, no certificates, and `psk_dhe_ke`. `nvme gen-tls-key --insert` provisions the key in the kernel keyring on each endpoint.

## Certificate policy

The client validates the server certificate chain against a caller-owned policy.
The `Config` struct seeds the policy at init time from `host_name`, `now_sec`,
`bundle`, `certificate_identity`, and `insecure_no_chain_anchor`; `core.policy`
remains public for advanced overrides after init:

```zig
var hs: tls.ClientHandshake = .init(.{
    .keypairs = try .init(keypair),
    .host_name = "example.com",      // SAN/CN check + SNI
    .now_sec = std.time.timestamp(),  // validity-period check
    .bundle = &bundle,                // trust-anchor anchoring
    .random = random,
});
// Advanced override (optional):
// hs.core.policy.insecure_no_chain_anchor = true;  // test/demo only
```

A client policy without `bundle` rejects the server Certificate unless the
caller explicitly sets `insecure_no_chain_anchor = true` for a test/demo
fixture. The bundle type is Zig's `std.crypto.Certificate.Bundle`; load it from
the trust anchors appropriate for your application and keep it caller-owned for
the connection lifetime. The insecure fixture mode still verifies
CertificateVerify key possession, but it does not authenticate the chain to any
trust root.

Set `certificate_identity = .leaf_fingerprint` to authenticate a self-signed
server without a CA bundle or the insecure override. After `connect`,
`peerCertificateFingerprint()` returns the SHA-256 digest of the exact DER leaf.
The application must authorize that digest. CertificateVerify still proves
possession of the leaf key and authenticates the handshake transcript.

Set `ServerConfig.client_certificate_identity = .leaf_fingerprint` for the
server role. After `accept`, `clientCertificateFingerprint()` returns the
client leaf digest. Both accessors return null before the handshake completes,
after an empty optional client Certificate, and after external-PSK or resumption
authentication. A PSK handshake sends no Certificate, so it has no leaf identity.

The fingerprint path enforces leaf KeyUsage, EKU, signature algorithms, and
`host_name` when configured. It does not check a lone leaf's validity period,
matching the existing no-anchor path. It does not build a certification path or
check an issuer signature for that leaf.

The two integration trust-store loaders have different OS policies.
`tls_nonblocking.anchors.loadSystem`/`addSystemCerts` take explicit
`SystemOptions` (`cert_file`, `cert_dir`) and never read the environment, so a
setuid caller must apply its own secure getenv; `cert_dir` is one directory and
colon-separated `SSL_CERT_DIR` lists are unsupported. `tls_std.trust_store.loadSystem`
ignores `SSL_CERT_FILE`/`SSL_CERT_DIR` and reads the macOS keychain on macOS and
fixed Linux paths. Both share the PEM decoder: malformed DER fails the load,
well-formed unsupported certificates are skipped and counted, expired anchors are
skipped, non-regular files such as FIFOs are skipped without blocking,
duplicate-subject roots both anchor chains, and anchor validity is checked
against the verification time.

## Server session tickets

After verifying client Finished, a server can issue one or more resumable TLS
1.3 tickets without allocating. Ticket identity encoding, persistence,
expiration, key rotation, replay policy, absolute resumption-chain lifetime,
and any client-auth identity continuity remain caller policy.

```zig
var prepared = try server.deriveTicketPsk();
defer prepared.secureZero();

// Stage prepared.psk and prepared.cipher_suite under this opaque identity, or
// include them in a caller-encrypted and authenticated stateless ticket.
const identity = "opaque-ticket";

// `fresh_ticket_age_add` came from the application's CSPRNG for this ticket.
const record = try server.sendNewSessionTicket(
    &prepared,
    .{
        .ticket_lifetime = 3600,
        .ticket_age_add = fresh_ticket_age_add,
        .ticket = identity,
    },
    &out.buffer,
);
try stream.writeAll(record);
server.completeWrite();
```

`deriveTicketPsk()` assigns a unique per-connection nonce and permits only one
prepared ticket at a time. RFC 8446 §4.6.1 puts `ticket_age_add` freshness on
the server; the engine owns no CSPRNG, so the caller must provide a fresh
cryptographically random value for every call. Ticket identities are non-empty
and at most 256 bytes so clients can cache them. The server emits one ticket per
record, caps issuance at 32 tickets per connection, and does not advertise
0-RTT from this API.

Clients that did not advertise `psk_dhe_ke` make ticket preparation fail with
`error.IncompatiblePskModes`. Commit a stateful ticket row only after the record
has been fully written. If identity construction or persistence fails, call
`discardTicketPsk()`; it erases the PSK and burns the nonce.

Issue and flush every userspace ticket before kTLS activation. A prepared ticket
blocks `tls_ktls.Server.activate`; after successful activation,
`deriveTicketPsk()` and `sendNewSessionTicket()` fail with
`error.KtlsTxActive`.

PSK resumption never implicitly preserves a client-certificate identity. A
server configured for fresh client authentication declines offered PSKs and
runs a full authenticated handshake. Applications that carry an identity in a ticket must authenticate and authorize
that caller-owned ticket state themselves.

## SNI (server name indication)

After `handleRecord` returns the first `.write` event (the ServerHello), the server can read the hostname the client requested:

```zig
if (server.clientServerName()) |name| {
    // select certificate based on `name`
}
```

`clientServerName()` returns `null` if the client sent no `server_name` extension. The slice points into the caller's record buffer; copy it if you need it past the next `handleRecord` call.

> Virtual hosting pattern: call `handleRecord` for the ClientHello, inspect `clientServerName()`, select the appropriate keypair/cert, call `setCredentials`, then send the authenticated flight with `sendServerFlightBuffered`.

## ALPN

Both sides offer protocol lists before the handshake begins:

```zig
// Client — via Config at init time
var hs: tls.ClientHandshake = .init(.{
    .keypairs = try .init(keypair),
    .host_name = "example.com",
    .now_sec = std.time.timestamp(),
    .random = random,
    .alpn_protocols = &.{ "h2", "http/1.1" },
});
// or after init:
// client.offerAlpn(&.{ "h2", "http/1.1" });

// Server
server.supportAlpn(&.{"h2"});
```

After the handshake, `selectedAlpnProtocol()` returns the negotiated protocol (or `null` if none was agreed). The server picks the first entry from its list that the client also offered; if both sides sent ALPN but no protocol matches, `acceptClientHello` returns `error.NoApplicationProtocol`. The client rejects a server-selected protocol that was not offered (`error.UnofferedAlpnProtocol`).

## RFC 10024 hybrid key exchange

Post-quantum key exchange is on by default. A client advertises and shares `x25519_mlkem768` without any configuration, and a server answers both ML-KEM-768 hybrids. `secp384r1_mlkem1024` is opt-in because it requires a P-384 keypair on every connection. Set `hybrid = .empty` on a client, or `hybrid_groups = &.{}` on a server, to restrict it to classical key exchange. `classical_groups` is the server's control in the other direction: an explicit list replaces the classical groups the server accepts, and `&.{}` refuses classical key exchange, so a ClientHello that offers nothing in `hybrid_groups` fails with `error.KeyExchangePolicyRejected`. A null list keeps the default order, X25519 then P-256 then P-384. OpenSSL, AWS-LC, BoringSSL, and native support all three RFC 10024 groups. The selected crypto backend supplies pure ML-KEM operations. The engine owns group negotiation and classical-secret composition. Approved-only builds advertise no hybrid groups and no X25519, so a client sends a P-256 first flight.

A caller that drives the state machine directly (`tls.handshake_core`) gets no default: `Client` stays classical until `offerHybrid()`, and `Server` until `supportHybrid()`. The recommended constants above are what the record-adapter types pass for you.

`tls.capabilities.active_backend` identifies the selected backend and the build's algorithm policy. `tls.capabilities.approved_only` reports compile-time narrowing. It does not prove the provider runtime mode. `supportsGroup(role, group)`, `supportsHybridGroup(role, group)`, and `supportsCipherSuite(suite)` report what the build advertises. Those answers are build policy, chosen from the backend and the approval flag at compile time. They do not probe the linked library and are not a provider guarantee, and `crypto.supportsParameterSet` answers what the backend family implements, not what the linked library exports. The evidence that the provider can answer each post-quantum group a build advertises is a test that completes a handshake over every one of them in each backend's CI lane. Provider operations can still fail at runtime.

The defaults are the whole configuration:

```zig
var client_keypairs: tls.ClientHandshake.KeyPairs = try .init(.generate());
defer client_keypairs.secureZero();
const client_config: tls.ClientHandshake.Config = .{
    .keypairs = client_keypairs,
    .host_name = "example.com",
    .now_sec = std.time.timestamp(),
    .random = client_random,
    // .hybrid defaults to .recommended: advertise and share X25519MLKEM768.
};
try client_config.validate();
var client: tls.ClientHandshake = .init(client_config);
defer client.deinit();

var server_keypairs: tls.ServerHandshake.KeyPairs = try .init(.generate());
defer server_keypairs.secureZero();
// .hybrid_groups defaults to both ML-KEM-768 hybrids.
const server_config: tls.ServerHandshake.ServerConfig = .{};
try server_config.validate(&server_keypairs);
const connection_config: tls.ServerHandshake.Config = .{
    .keypairs = server_keypairs,
    .random = server_random,
};
var server: tls.ServerHandshake = .init(server_config, connection_config);
defer server.deinit();
```

Name the groups explicitly to pick another one. `tls.capabilities.HybridPolicy.recommended` is the default client policy and `tls.capabilities.recommended_server_groups` the default server list, so a build can narrow or widen either:

```zig
const groups = [_]tls.kex.NamedGroup{.x25519_mlkem768};
try tls.capabilities.validateHybridGroups(.client, &groups);
try tls.capabilities.validateHybridGroups(.server, &groups);
```

Set `initial_key_share = null` to omit the hybrid share from ClientHello1. A compatible server can select the group through HelloRetryRequest.

Both roles read the group the connection settled on with `negotiatedGroup()`. A server that must not use classical key exchange refuses it before any key derivation: set `classical_groups = &.{}` and a ClientHello that offers no hybrid group fails with `error.KeyExchangePolicyRejected`, which maps to `handshake_failure`. The client's equivalent is `classical_fallback = .reject` below. `negotiatedGroup()` remains the after-the-fact check for a connection that was accepted. A resumed handshake reports the group used by the resumed handshake.

A hybrid offer still permits classical key exchange, because every client keeps the classical groups in `supported_groups` for peers that cannot answer a hybrid share. A client that will not accept that sets `classical_fallback = .reject`:

```zig
const policy: tls.capabilities.HybridPolicy = .{
    .supported_groups = &.{.x25519_mlkem768},
    .initial_key_share = .x25519_mlkem768,
    .classical_fallback = .reject,
};
```

A ServerHello that selects X25519 or P-256 then fails with `error.ClassicalKeyExchangeRejected`, which maps to `handshake_failure`, before any key derivation. `.reject` with no hybrid group in the policy is a configuration error (`error.HybridGroupUnavailable`). Invalid explicit policy never causes a silent classical fallback. A failure after hybrid selection ends the handshake.

`error.InvalidHybridPolicy` reports malformed lists or an inconsistent initial share. `error.HybridGroupUnavailable` reports compile-time backend policy. `error.MissingP384KeyPair` reports absent P-384 material.

`secp384r1_mlkem1024` requires a P-384 keypair on each enabled role. All three group values can appear in one policy.

The group slices are borrowed. They must outlive the handshake. A configuration reused across connections needs them until every connection that borrowed it ends.

Call `tls-std` option `validate()` methods before socket creation. `connect` and `accept` repeat validation before key generation.

# Integrations

The drive loop is the protocol boundary. What changes by transport model:

## Blocking `std.net.Stream`

[`examples/tcp_loopback.zig`](https://github.com/baskingspot/tls/blob/main/examples/tcp_loopback.zig) drives a client and a server over loopback TCP. Read into `RecordBuffer.writable()`, feed each complete record to the engine, `writeAll` each emitted record, then call `completeWrite()`. [`tls_std`](https://github.com/baskingspot/tls/blob/main/integrations/tls-std/README.md) packages that shape as a wrapper.

## In-memory transport

[`examples/in_memory_handshake.zig`](https://github.com/baskingspot/tls/blob/main/examples/in_memory_handshake.zig) connects both engines by passing record slices directly. It uses the low-level hooks (`acceptClientHello`, `processServerHello`, `processClientFinished`, `receiveApplicationData`) because there is no byte-stream transport to frame with `RecordBuffer`.

## epoll

[`examples/epoll_pingpong.zig`](https://github.com/baskingspot/tls/blob/main/examples/epoll_pingpong.zig) is Linux-only and non-blocking. It uses `tls.Outbox` for the write side: keep at most one emitted record queued, wait for writability when the socket blocks, and do not call another record-producing method until the outbox drains. Reads still fill `RecordBuffer.writable()`.

## io_uring

[`examples/iouring_pingpong.zig`](https://github.com/baskingspot/tls/blob/main/examples/iouring_pingpong.zig) is Linux-only. Setup may use ordinary blocking `listen`, `accept`, and `connect`; the record data path submits sends and receives through the ring. The pending-write rule still applies: every emitted record completes through the ring before the next call that can advance protocol state.

## Caller-driven readiness servers

`tls_nonblocking.Server` accepts bytes and exposes output without transport I/O.
It works with a caller-owned readiness loop on Linux and macOS. The caller keeps
one connection state and its buffers in each fixed slot.

`next()` reports handshake completion and borrowed plaintext. `write()` accepts
one fragment or returns `WouldBlock` without acceptance. `sendBuffer()` and
`sent(n)` preserve partial writes. `receiveBuffer()` and `received(n)` bound input
storage. `endInput()` reports EOF without a false `close_notify`.

The [integration contract](https://github.com/baskingspot/tls/blob/main/integrations/tls-nonblocking/README.md)
defines buffer lifetimes and readiness interests. It also covers ALPN and shutdown,
the `issue_ticket` and `new_session_ticket` events, the `Client.Options.key_log`
NSS key-log callback, the byte and system trust-anchor loaders, and the
per-connection deadline callers need when sharing overflow slots.

## kTLS

[`tls_ktls`](https://github.com/baskingspot/tls/blob/main/integrations/tls-ktls/README.md) exports traffic keys for Linux kTLS and drives the kernel data plane after the userspace handshake. [`examples/ktls_pingpong.zig`](https://github.com/baskingspot/tls/blob/main/integrations/tls-ktls/examples/ktls_pingpong.zig) is the runnable version.

## kTLS key export

After the handshake is connected, `txKtlsInfo()` and `rxKtlsInfo()` return copied Linux kTLS key material for the current traffic-key epoch. `tx` is the local write direction; `rx` is the peer write direction. The core still does no socket I/O and does not call `setsockopt`.

The Linux [`integrations/tls-ktls`](https://github.com/baskingspot/tls/blob/main/integrations/tls-ktls/README.md) package owns the safe activation and data-plane lifecycle. It requires an empty `RecordBuffer`, no pending engine write, no unanswered KeyUpdate request, and an application-level barrier preventing the peer from racing a new record into the socket during activation; keeps key snapshots internal to immediate `setsockopt` calls; receives control-record metadata with `recvmsg`; processes kernel-decrypted records through `receiveKtlsRecord`; ratchets external TX records through `ratchetKtlsTx`; and sends `close_notify` explicitly. Use that package instead of open-coding the sequence from the raw getters.

The raw exports remain available for specialized integrations. They are immediate-use snapshots: retaining one across any record operation, or reinstalling stale sequence/key material, can cause epoch desynchronization or nonce reuse.

# C ABI

The C surface is partial and client only: `include/baskingspot_tls.h`,
`libbaskingspot_tls.a` from `zig build -Dcapi -Dcrypto=openssl`, and
`examples/c_client.c`. The C ABI requires a libcrypto backend and rejects
`-Dcapi -Dcrypto=native`. It is wired into `just ci` as `capi-ci`.

**Warning:** the only published initializer,
`baskingspot_tls_client_init_insecure`, does not authenticate the server
(`insecure_no_chain_anchor`); it is for tests and demonstrations, not
production. Every emitted-record `out` buffer must be at least
`BASKINGSPOT_TLS_MAX_RECORD_LEN` bytes. A smaller buffer returns
`BASKINGSPOT_TLS_ERR_BUFFER_TOO_SHORT`; for `handle_record` this happens after
the input record was decrypted in place, so that error is not retryable and the
connection must be closed. `baskingspot_tls_version()` returns the package
version.

The C names are not the package name. A C symbol namespace has to survive being
linked into programs that already carry LibreSSL, mbedTLS, or wolfSSL, so it
names the project rather than the protocol: `baskingspot_tls_*` symbols,
`BASKINGSPOT_TLS_*` enumerators, `BASKINGSPOT_TLS_H` for the guard. `tls_*`
and `libtls.a` are LibreSSL's, and a short abbreviation reads as noise in a
linker error.

# Performance

The only committed native-vs-libcrypto comparison measures AES-256-GCM seal/open
over a keyed context on `launchpad` (Neoverse-V3) at revision `94957db`. It
predates crypto v0.1.0 and is historical, not a current claim. A local
re-measurement at `39b8473` on the same host (OpenSSL 3.5.9, load average about
5) measured native at about 0.70-0.77x the OpenSSL time at 4 KiB and 16 KiB; that
is a measurement under load, not a publishable capture. No current committed
native capture exists. Native remains the development backend; libcrypto is both
the production and the throughput choice.

The captures below measure libcrypto builds against libssl and rustls.

It is faster than OpenSSL's libssl on every comparable application-data row
measured, on x86_64, aarch64, and macOS Apple Silicon. Against rustls it wins
every AES-GCM row on x86_64 and macOS and 26 of 30 AES-GCM rows on the
aarch64 `c7g.2xlarge` capture (trailing by 0.7-5.6% on 16B and 128B
server-to-client rows), and loses on small ChaCha20 records.

Headline row: AES-128-GCM ping-pong at 1350-byte records, near the common MTU
boundary, from the x86_64 capture
([`docs/research/perf/20260712-102422-ec2-c7i-2xlarge/`](https://github.com/baskingspot/tls/blob/main/docs/research/perf/20260712-102422-ec2-c7i-2xlarge/)):

| impl           |  ns/op |     vs `tls` |
| -------------- | -----: | -----------: |
| `tls`          |  790.7 |              |
| rustls         | 1447.5 | 1.83x slower |
| OpenSSL libssl | 1820.5 | 2.30x slower |

On this row the engine executes 42.7% of libssl's cycles per op and 54.8% of
rustls's. The perf counters and hot symbols are captured next to the timings.
libssl spends the difference in `WPACKET` and `tls13_cipher` wrapper work over
the same OpenSSL primitive. rustls spends it in `ChunkVecBuffer::write_to`, an
AVX-512 memmove, and malloc.

The evidence is three n=10 captures: a `c7i.2xlarge` (Intel Xeon, x86_64), a
`c7g.2xlarge` (Graviton3, aarch64), and an M1 Max (macOS). OpenSSL 3.6.3,
rustls 0.23.4x, Zig 0.15.2 fast mode, captured before the library required Zig
0.16; the relative deltas stand and the absolute numbers are historical. The
smallest win over rustls on a comparable AES-GCM row is +69.86% on x86_64 and
+59.51% on macOS; on the canonical aarch64 capture tls wins 26 of 30 AES-GCM
rows and trails by 0.69-5.60% on the four 16-byte and 128-byte server-to-client
rows. The smallest win over libssl is +65.25% on x86_64, +24.16% on aarch64, and
+29.87% on macOS. Every comparable row carries a confidence interval and
p=0.000.

Where it loses:

- **Four AES-GCM rows on aarch64.** On the canonical `c7g.2xlarge` capture,
  rustls leads by 0.69-5.60% on the 16-byte and 128-byte server-to-client rows;
  tls wins the other 26 of 30 AES-GCM rows.
- **Small ChaCha20 records.** On x86_64, rustls is 50% to 56% faster at 16 and
  128 bytes. The samples sit in OpenSSL's ChaCha symbols, not in the framing, so
  this is a backend-primitive gap, not a record-path one. On aarch64 the two tie
  at 16 bytes and rustls is about 20% ahead at 128 bytes. The engine wins from
  1350 bytes up on both.
- **Measurement shapes differ.** rustls's harness times batches. The engine's
  and libssl's time single iterations. The row-by-row equivalence accounting is
  in [`docs/research/PERFORMANCE.md`](https://github.com/baskingspot/tls/blob/main/docs/research/PERFORMANCE.md).
- **The handshake is not a head-to-head.** The library verifies the server's
  CertificateVerify signature, rustls's harness uses a `NoVerifier` that skips
  it, and libssl's behavior without a trust store is opaque. That row is
  reported on its own and never quoted as a comparison.

AMD and older Graviton parts are not measured. Full row tables, methodology, and
the mechanism writeups are in
[`docs/research/PERFORMANCE.md`](https://github.com/baskingspot/tls/blob/main/docs/research/PERFORMANCE.md). The 15%
regression gate compares a fresh n=10 capture against the committed baseline
(`just bench-regression-check`). It runs on EC2, by hand, not in CI.

# Limits

- **A drop-in OpenSSL replacement.** The engine is the TLS state machine. The core does not open sockets, load OS trust stores, or give you a `connect()`. `tls_std` provides those on `std.Io.net`; every other transport is yours to drive.
- **The full TLS feature set.** It supports a bounded TLS 1.3 surface. [`PRODUCTION_READINESS.md`](https://github.com/baskingspot/tls/blob/main/PRODUCTION_READINESS.md) is the authority on what is proven and what is not.
- **A stable API.** Signatures move between minor releases. Pin a version and read the docs at that tag.
- **TLS 1.2, DTLS, and Windows.** Out of scope. There is no downgrade target, and the library runs on Linux and macOS only.
- **Exporters.** Not implemented, and not planned until someone asks for one.
- **A general io_uring or arbitrary-runtime wrapper.** The in-tree integration packages cover `std.Io` and Linux kTLS without moving transport I/O into the core engine.
- **Automatic rekey in the bare engine.** The AES-GCM TX limit stops application data at `2^24` records per key with `error.KeyUpdateRequired`; `KeyUpdate` and alerts remain sendable, RX enforces only the `u64` sequence wrap, `tls_std` and `tls_nonblocking` send `KeyUpdate(update_not_requested)` one record before the limit, and direct engine callers use `txKeyUpdateDue()`/`sendKeyUpdate()`.
- **Post-handshake reassembly on the client.** A `NewSessionTicket` or `KeyUpdate` split across records reassembles from caller-owned storage: `ClientHandshake.Config.reassembly` (inherited by `EstablishedClientSession` on extraction), `EstablishedClientSession.bindPostHandshakeStorage`, `tls_nonblocking.Buffers.reassembly` (for `tls_nonblocking.Client`; `SocketClient` has no reassembly storage), or `tls_std.Config.post_handshake_reassembly_storage`. Without a buffer, a fragmented post-handshake message still fails with `error.UnexpectedEof`; the wrappers default to no buffer and expose the option where an application is willing to pay the storage.
