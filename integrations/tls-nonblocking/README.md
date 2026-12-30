# tls-nonblocking

Caller-driven TLS 1.3 transports for Zig 0.17.

`tls_nonblocking.Server` and `tls_nonblocking.Client` turn transport bytes into
borrowed plaintext and expose one outbound record at a time. The caller owns the
socket and the readiness loop. No handshake operation waits for a peer, and
neither transport allocates. The integration has no runtime dependency.

`Client` takes the same shape as `Server`: `next()` returns one event, `write()`
returns the bytes it accepted, and the caller acks wire bytes with `sent()`.
Neither enforces ALPN. A caller that requires `h2` reads `selectedAlpn()` after
`handshake_complete` and rejects the connection itself, because requiring a
protocol is policy, not framing. `close_notify` and `closed` are separate events:
RX can end while TX stays open (RFC 8446 §6.1).

Readiness status lives in [`PRODUCTION_READINESS.md`](../../PRODUCTION_READINESS.md).

On the default native backend, crypto v0.1.0 compiles vendored `fastp` and
`fastpq` C and assembly. ML-DSA signing can reach about 170 KiB of stack and
`fastp` up to 56 KiB; reserve 192 KiB per thread that may sign, or keep ML-DSA
off small-stack fibers. Lazy curve initialisation is a spin wait that is not
fork-safe, and affected Intel cores require process-wide speculative store
bypass disablement. The fastp work pool keeps eight process-global slots and
falls back to `page_allocator` for about 70 KiB when all are busy, so not every
primitive buffer is caller-owned.

## Blocking socket client

`SocketClient` drives `Client` over a connected `std.Io.net.Stream`. It presents
plaintext `Io.Reader` and `Io.Writer` interfaces and completes the handshake in
`init`. The caller owns and closes the socket on success and failure. `deinit`
releases only TLS buffers and any bundle it built from `trust.pem`, including
after a failed `init`.

```zig
var connection: transport.SocketClient = undefined;
try connection.init(gpa, io, socket, .{
    .trust = .{ .pem = pem },
    .host_name = "example.com",
    .now_sec = now_sec,
    .alpn = &.{"h2"},
    .deadline_ns = deadline_ns,
});
defer connection.deinit();
const reader = connection.reader();
const writer = connection.writer();
```

With `trust = .pem`, the connection owns and frees the CA bundle. `.bundle`
borrows the caller's store until `deinit`. `.none` requires either
`certificate_identity = .leaf_fingerprint` or the test-only `insecure_no_chain_anchor`.

With `.leaf_fingerprint`, the application authorizes the server after `init`
returns. `peerCertificateFingerprint()` gives you the SHA-256 digest of the
server's leaf certificate. If the server requests a client certificate, it can
receive yours **before you check its fingerprint**.

`SocketClient` borrows `credentials` until `init` returns.
`ClientHandshake.ClientCredentials.init` parses the chain. The caller must
supply a signer that matches the leaf key. `PrivateKey.pairsWith` checks the
pair. A successful `init` does not prove that the server accepted your certificate.

`SocketClient` borrows `host_name`, the ALPN slice, its entries, and their bytes
until `deinit`. `selectedAlpn` reports the authenticated choice. The caller
decides which protocols to accept.

`Options.deadline_ns` and `setDeadline` use absolute monotonic nanoseconds for
read waits, including the eager handshake. They do not bound writes. `TimedOut`
sets `expired`; cancellation does not. An Io implementation that cannot wait for
a socket read concurrently returns `error.ConcurrencyUnavailable`.
`readError` and `writeError` recover the cause collapsed by the std
interfaces. `peerAlert` retains the peer's exact alert after
`error.PeerAlert`. Bare transport EOF is `UnexpectedEof`. An authenticated
`close_notify` ends the plaintext reader with `error.EndOfStream`.

Timed reads reap pending batch operations before they return. A concurrent
successful completion retains its received bytes. A successful await without
a completion returns `error.NoReadCompletion`, not a timeout.

## Import

The root package exports this module with no build option to set:

```zig
const tls_dep = b.dependency("tls", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tls_nonblocking", tls_dep.module("tls_nonblocking"));
```

```zig
const transport = @import("tls_nonblocking");
const tls = transport.core;
```

## Trust anchors from bytes

A caller that holds a PEM bundle in memory — a conformance runner or a config
blob — loads it without touching the filesystem:

```zig
var bundle: Certificate.Bundle = .empty;
defer bundle.deinit(gpa);
const added = try transport.anchors.addCertsFromPemBytes(&bundle, gpa, pem, now_sec);
```

`added` is the number of anchors the bundle gained. std drops an expired
certificate or one with an unrecognized object identifier without an error, so
zero means the trust store came up empty. `now_sec` is the caller's clock;
anchors are skipped when it is past their `notAfter`.

Use `anchors.build(gpa, pem, now_sec)` when the caller wants a complete owned
store. It returns `NoTrustAnchors` for an empty result and discards every anchor
if a later PEM block fails. Call `deinit(gpa)` on the returned bundle.

### Trust anchors from the OS store

`anchors.loadSystem(allocator, now_sec, options)` and
`anchors.addSystemCerts(bundle, gpa, now_sec, options)` load Linux and macOS
stores without `std.Io` or environment reads. `options` is `SystemOptions`:
`cert_file` uses one PEM bundle exclusively, `cert_dir` uses one directory, and
both fall back to the standard distro paths when unset. The loader never calls
`getenv`: callers that honor `SSL_CERT_FILE` or `SSL_CERT_DIR` read the
variables themselves and pass the values, because `std.c` getenv is not a secure
getenv for setuid programs. `cert_dir` is one directory; colon-separated
`SSL_CERT_DIR` lists are unsupported and fail closed.

Every PEM block passes the DER pre-check. Malformed DER is an error, while a
well-formed certificate tls does not support (unrecognized OID, unsupported
version, or unsupported critical extension) is skipped and counted in
`LoadCounts`; expired certificates are skipped. Non-regular entries (FIFOs,
devices, directories, including symlinks to them) are skipped without blocking.
`loadSystem` returns `TrustStoreUnavailable` when nothing usable loads. The
macOS store used here is `/etc/ssl/cert.pem`, not the keychain:
`tls_std.trust_store.loadSystem` is a separate loader that ignores
getenv overrides and reads the macOS keychain on macOS and fixed Linux paths.

### Key log

`Client.Options.key_log` takes an optional `tls.traffic_secrets.KeyLog`
callback and emits NSS `SSLKEYLOGFILE` lines for early, handshake, and
application traffic secrets as each level completes. The format helpers
(`KeyLogLabel`, `max_keylog_line_len`, `formatKeyLogLine`) do no file I/O. The
client retains the callback's scratch secrets only while the option is set and
wipes them at `handshake_complete`, on failure (after flushing lines already
derived), and in `deinit`; the callback owns any file handling and failure
policy.

## Connection storage

The caller supplies these disjoint buffers:

- `Buffers.record`: at least `tls.RecordBuffer.min_limited_storage` bytes for input records and in-place decryption. Use `tls.RecordBuffer.min_storage` to accept every legal record directly; smaller rings can share an `OverflowPool` for larger records.
- `Buffers.out`: empty when writes use transient scratch, or at least `tls.RecordLayer.overhead + 1` bytes for one outbound application record. An 8,192-byte buffer accepts at most 8,170 plaintext bytes per call.
- `Buffers.reassembly`: optional caller-owned storage for a fragmented post-handshake `KeyUpdate` or `NewSessionTicket`. Empty rejects such a fragment with `error.UnexpectedEof`; the buffer stays borrowed for the connection's life and must be disjoint from `record` and `out`.
- `Server.HandshakeScratch`: one server handshake engine, one shared handshake buffer covering fragmented-ClientHello and client-flight reassembly, the ServerHello response, and full-sized handshake flight output, plus the leaf public key storage retained between client Certificate and CertificateVerify. Pool these by concurrent handshakes, not by live connections.
- `ServerHandshake.Config.client_cert_buffer`: storage for an optional client certificate chain, when the client-auth policy requires it.
- `Client.HandshakeScratch`: one client handshake engine plus its handshake-message reassembly buffer and leaf public key storage. Pool these by concurrent handshakes, not by live connections; `Client.init()` takes it and releases it at `handshake_complete`.

A fixed connection slot can contain the buffers beside `Server`:

```zig
const Slot = struct {
    server: transport.Server,
    record: [tls.RecordBuffer.min_storage]u8,
    out: [tls.frame.max_wire_record_len]u8,
};

var scratch: transport.Server.HandshakeScratch = .init;
```

A small-ring slot can instead use 8 KiB buffers. Set
`Options.handshake.record_size_limit` so RFC 8449 peers bound their records to
the ring. Peers without that extension can still send a legal 16 KiB record;
share caller-owned overflow slots rather than pinning full record storage on
every connection:

```zig
var slots: [4]transport.Server.OverflowSlot = undefined;
var overflow: transport.Server.OverflowPool = .init(&slots);
const options: transport.Server.Options = .{
    .handshake = listener_config,
    .overflow_pool = &overflow,
};
```

The server acquires a slot only once the small ring is full and copies the
buffered prefix into it. A peer-supplied 5-byte header alone does not hold a
slot, but a peer that fills the ring with an oversized record's prefix can pin
one until the record completes or the connection is torn down; enforce a
per-connection read/handshake deadline and reserve or cap handshaking connections
if unauthenticated peers must not exhaust the pool. Contiguous one-shot AEAD on
native and all libcrypto-family backends requires this one bounded copy. The
slot stays pinned while plaintext is borrowed and returns to the pool after the
final `consumeApplication(n)`, or on teardown. If all slots are busy, `next()`
returns `need_overflow_buffer` without consuming or dropping the prefix. Retry
that connection after another connection releases a slot. Without a pool, a
record larger than the configured ring fails with `RecordExceedsStorage`.

The scratch is separate because `Server` extracts an `EstablishedSession` and
`Client` extracts an `EstablishedClientSession` at `handshake_complete`,
releasing the handshake engine and its reassembly buffer from the live slot.
A client slot holds the compact `Client` beside its record and output buffers:

```zig
const ClientSlot = struct {
    client: transport.Client,
    record: [tls.RecordBuffer.min_storage]u8,
    out: [tls.frame.max_wire_record_len]u8,
};

var client_scratch: transport.Client.HandshakeScratch = .init;
```

`SocketClient` owns only its record and output buffers. Because `init()` runs
the handshake to completion before returning, its handshake scratch lives on
`init()`'s stack frame, is used for the handshake, and is wiped before return;
the finished `SocketClient` carries the compact session, not the engine.

Initialize `Server` in its final slot. Do not move or copy a live connection.
Supply fresh ephemeral keys and random bytes for each connection.

Build `Options` once for the listener. Reuse it for every accepted connection.
`Options` contains no keypairs, random values, or connection buffers.

`Server.init()` accepts `Options`, a `HandshakeScratch`,
`ServerHandshake.Config`, and `Buffers`. `Client.init()` takes the same shape
with `Client.HandshakeScratch` and `ClientHandshake.Config`. `Options.handshake`
is the core's
`ServerHandshake.ServerConfig`. Construct its credentials once per rotation
with `ServerHandshake.Credentials.init`, which validates the DER chain and
retains its required-signature bitset. `ConfiguredCredentials.by_server_name`
selects among those credentials by exact SNI HostName and has an optional
fallback for absent or unmatched names.

Credential DER and `PrivateKey` storage must remain alive until every handshake
using that generation completes; established connections no longer reference
them. Retained listener configuration such as ALPN remains alive until
`deinit()`. `ServerHandshake.Config` supplies one connection's keypairs, random,
and optional client-certificate storage. Initialization performs no handshake
or transport I/O.

After the handshake, `canDetachBuffers()` reports whether RX, TX, plaintext,
and overflow storage are all drained. `detachBuffers()` then returns the
caller's `Buffers` and leaves only the compact `Server`, including its inline
control-record storage. `attachBuffers(buffers)` attaches fresh storage when
activity resumes; the new buffers may have different sizes. Detachment is not
available during the handshake or while a partial record, pending plaintext,
or output remains.

`Server.deinit()` releases backend handles, erases inline secrets, and returns
any overflow slot. Repeated calls are harmless. It does not erase borrowed
buffers. Erase those buffers before reuse if their contents require it.

Run `zig build footprint` from this directory to measure the server, client,
established sessions, handshake scratches, and socket-client slots on your
target. The report excludes shared credentials, trust anchors, optional
client-certificate storage, and backend allocations. The engine owns no
allocations. Libcrypto can allocate internally, and native fastp can allocate
through its work-pool fallback. On aarch64-linux native, the report measures
`Server` 1,392 bytes, `Client` 1,488, `EstablishedSession` 1,216,
`EstablishedClientSession` 1,296, `ClientHandshake` 3,520,
`Server.HandshakeScratch` 40,896, `Client.HandshakeScratch` 71,968, and
`SocketClient` 35,056.

## Readiness loop

All calls for one connection must run serially. Separate connections share no
mutable driver state. The caller sets deadlines and a per-turn work budget.

1. Call `next()` until the connection needs transport I/O or reaches the work budget.
2. If `sendBuffer()` is nonempty, attempt a nonblocking write.
3. Pass only the accepted byte count to `sent(n)`.
4. If `receiveBuffer()` is nonempty, attempt a nonblocking read into that slice.
5. Pass a positive byte count to `received(n)`.
6. On transport EOF, call `endInput()`.
7. After any progress, call `next()` again before a readiness wait.

`EAGAIN` consumes nothing. A short write retains the unsent tail. An empty
`receiveBuffer()` means backpressure, not EOF. Do not retain a buffer slice across
calls that advance its state.

Never read from or write to the socket except through `receiveBuffer()` /
`received(n)` and `sendBuffer()` / `sent(n)`. On an encrypted connection the fd
carries ciphertext, so a read taken directly from the socket bypasses record
framing: the next `next()` sees its bytes missing and a caller that parses the
returned bytes reads a TLS record header as if it were protocol data. A deadline
is the most common reason to reach for the fd, and it is the wrong reason. Set the
socket nonblocking, wait for readiness with the deadline, and still move the bytes
through these four calls.

| Event | Caller action |
| --- | --- |
| `need_input` | Watch readability. Also watch writability if `sendBuffer()` is nonempty. |
| `need_output` | Drain `sendBuffer()`, then call `next()` without a readiness wait. |
| `need_overflow_buffer` | Preserve the connection and retry after another connection releases an overflow slot. |
| `progress` | Call `next()` again within the work budget. |
| `issue_ticket` | Server only: seal into caller storage and call `sendSessionTicket()` or `skipSessionTicket()` before extraction; calling `next()` skips and wipes it. |
| `new_session_ticket` | Client only: borrowed ticket; call `deriveSessionTicket()` while it is fresh. |
| `handshake_complete` | Check `selectedAlpn()` before application use. |
| `application_data` | Consume borrowed plaintext with `consumeApplication(n)`. |
| `early_data` | Apply the replay policy before use, then call `consumeApplication(n)`. |
| `key_update` | Call `next()` to queue any required response. |
| `close_notify` | Mark RX closed and continue any required TX work. |
| `closed` | Stop reads. Drain TX or call `closeWrite()`. |

`next()` processes at most one input record. Decrypted plaintext remains pinned
until the caller consumes every byte. Partial consumption exposes the remaining
slice on a later application event. It also prevents input-buffer compaction.
A required KeyUpdate response, or an automatic `KeyUpdate(update_not_requested)`
when the TX key reaches its AEAD usage-limit threshold (`txKeyUpdateDue()`),
can precede that event without a plaintext release.

A connected server can process input while an unrelated outbound record remains
partly sent. `need_input` therefore does not imply an empty output buffer.

For HTTP/2, set `Options.handshake.alpn_protocols` to `&.{"h2"}`. Require
`selectedAlpn()` to equal `"h2"` at `handshake_complete`. A peer that omits ALPN can
complete TLS with no selected protocol. A disjoint ALPN offer fails with
`NoApplicationProtocol`.

The core config controls PSK lookup and optional 0-RTT acceptance. The default is
off. `early_data` is distinct from authenticated `application_data` and precedes
`handshake_complete`. The caller owns ticket policy and replay rejection.

## Application output and shutdown

`write(plaintext)` accepts at most `tls.frame.max_plaintext_len` bytes per call,
or fewer when RFC 8449 negotiates a smaller outbound limit or `Buffers.out` has
less capacity. It copies the accepted fragment into the output record for
encryption. It retains no reference to the plaintext. The caller retains any
unaccepted suffix.

`writeWithScratch(plaintext, scratch)` uses a caller buffer for one write and
applies the same fragmentation rules. `scratch` must be disjoint from input
storage and remains borrowed by `sendBuffer()` until `sent()` drains the final
byte. This permits `Buffers.out = &.{}`. KeyUpdate responses, fatal alerts, and
`closeWrite()` use the server's small inline control buffer and need no
permanent or transient application-output storage.

`WouldBlock` accepts zero bytes. Drain output and call `next()` before a retry.
When the TX key is one record from its AEAD usage limit, `write()` and
`writeWithScratch()` queue `KeyUpdate(update_not_requested)` and return
`WouldBlock` without accepting plaintext; try again after the output drains.
A required KeyUpdate response and the automatic rekey precede later application
output and `closeWrite()`.

`closeWrite()` queues `close_notify` after accepted output. It can return
`WouldBlock`. Drain output and retry after `next()`. This closes TX only and never
closes the socket. A peer's `close_notify` closes RX only.

Transport EOF drains buffered records and plaintext first. Without an authenticated
`close_notify`, the next input request fails with `UnexpectedEof`.

Errors latch permanently. `PeerAlert` discards queued output. `lastPeerAlert()`
preserves the exact alert. Close the socket without an alert response.

For a local protocol error, preserve any partly sent record. Drain it, then call
`next()` again to queue a best-effort fatal alert. The original error remains
latched. Enforce a write deadline and abandon a peer that cannot drain output.

## Tests

From this directory:

```sh
just ci
zig build test -Doptimize=safe
zig build test -Doptimize=fast
```

The OpenSSL server test forces three-byte writes and seven-byte reads over a real
socket. Its test adapter uses `poll`, `recv`, and `send`. Those calls are absent
from the library module.

Two OpenSSL `s_server` tests exercise `SocketClient` in the normal test gate.
The exchange test verifies a generated certificate and hostname and negotiates
`h2`. It caps socket reads at seven bytes and writes at three bytes. It holds
plaintext partially consumed while OpenSSL requests a KeyUpdate. The OpenSSL
trace must record the client's `update_not_requested` response. OpenSSL
authenticates the client's `close_notify` and sends its own. The alert test
requires `no_application_protocol` after a disjoint ALPN offer.
