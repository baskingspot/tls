//! tls-std: opinionated TLS 1.3 stream wrapper over `std.Io.net` (Zig 0.16 and
//! 0.17).
//!
//! Converts a connected `std.Io.net` stream into a TLS connection so a caller
//! can `connect`/`read`/`write`/`close` without writing a Sans-I/O drive loop.
//! This is the reference integration; tls-ktls adapts its
//! handshake-to-completion loop. See #77.
//!
//! Design: eager handshake (connect/accept run the full handshake before
//! returning), honest `Io.Reader`/`Io.Writer` seam (every stdlib reader API
//! works, including the cross-record ones an HTTP parser needs), and
//! comptime-sized caller-visible buffers so the ~67 KB default is a choice
//! rather than a tax.
//!
//! One reader task and one writer task can use a connected Stream concurrently.
//! TX operations share an `Io.Mutex` because record encryption advances the TX
//! sequence before the transport write completes. Reader-side KeyUpdate
//! responses use the same lease, so their wire order matches the TX key epoch.
//! Multiple readers or multiple writers remain unsupported because each
//! `Io.Reader` or `Io.Writer` interface owns mutable staging state.
//!
//! Call `abort()` to wake blocked halves. Join both tasks before `close()` or
//! `deinit()` tears down the socket and secret storage.
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const net = Io.net;
const testing = std.testing;
const mem = std.mem;
const crypto = std.crypto;
const posix = std.posix;
const builtin = @import("builtin");

const tls = @import("tls");
/// Re-export tls so consumers of tls-std can reach the core if needed.
pub const core = tls;
/// Trust-anchor loading for the `.system_bundle` policy, and for a caller that
/// wants to load anchors from its own PEM file or bytes.
pub const trust_store = @import("trust_store.zig");
const alert = tls.alert;
const frame = tls.frame;
// One classification of the ~90 core handshake errors, shared by every
// integration. The public sets below are thin projections of it.
const errors = tls.errors;
const Class = errors.Class;
const HandshakeError = errors.HandshakeError;
const classify = errors.classify;
const RecordBuffer = tls.RecordBuffer;

// ───────────────────────────────
// Verification policy (client)
// ───────────────────────────────

/// Client certificate verification policy. Required — there is no default, so
/// no caller can get an unverified connection by omission. See README.
pub const Verify = union(enum) {
    /// Load the OS trust store with `gpa` and verify the server certificate
    /// chain against it. The bundle is freed before `connect` returns, so a
    /// client opening many connections should build one bundle and pass
    /// `.bundle` instead of rescanning the trust store per connection. A store
    /// entry whose DER is malformed fails the load; it does not crash (#177).
    system_bundle: mem.Allocator,
    /// Verify against a caller-owned bundle (pin a root / custom store).
    /// Borrowed for the duration of the handshake.
    bundle: *const crypto.Certificate.Bundle,
    /// Skip chain-anchor verification (sets tls `insecure_no_chain_anchor`).
    /// Hostname verification still runs unless `host` is null. Demo/test only.
    insecure,
    /// Identify the exact server leaf by SHA-256 without a CA bundle.
    /// Read `info().peer_fingerprint` after `connect` and authorize it in the application.
    leaf_fingerprint,
};

// ───────────────────────────────
// Client authentication (mTLS)
// ───────────────────────────────

/// Client credentials for TLS client authentication. `cert_chain` is DER,
/// leaf first; `signer` signs the client CertificateVerify. All borrowed for
/// the handshake: the DER bytes, the slice-of-slices, and the `PrivateKey`
/// backing the signer must outlive `connect`. RFC 8446 §4.4.2, §4.4.3.
pub const ClientCredentials = struct {
    cert_chain: []const []const u8,
    signer: tls.signature.Signer,
};

fn coreClientCredentials(
    credentials: ClientCredentials,
) tls.ClientHandshake.ClientCredentials.InitError!tls.ClientHandshake.ClientCredentials {
    return .init(.init(credentials.cert_chain), credentials.signer);
}

/// Trust anchors for verifying a client certificate chain. A server
/// authenticating clients must decide where its anchors come from — there is
/// deliberately no system-bundle mode here, because pinning your own CA is
/// the normal mTLS deployment shape, not a fallback.
pub const ClientTrust = union(enum) {
    /// Verify the client chain against a caller-owned bundle. Borrowed for
    /// the duration of the handshake.
    bundle: *const crypto.Certificate.Bundle,
    /// Skip chain-anchor verification. The client CertificateVerify signature
    /// still proves possession of the private key. Demo/test only.
    insecure,
    /// Identify the exact client leaf by SHA-256 without a CA bundle.
    /// Read `info().client_fingerprint` after `accept` and authorize it in the application.
    leaf_fingerprint,
};

/// Server-side client-certificate policy. RFC 8446 §4.4.2. Default `.none`.
pub const ClientAuth = union(enum) {
    /// Do not request a client certificate.
    none,
    /// Request one; an empty client Certificate is accepted and
    /// `info().client_identity` is null.
    optional: ClientTrust,
    /// Request one; an empty client Certificate aborts the handshake with
    /// `ClientCertificateRejected`.
    required: ClientTrust,
};

// ───────────────────────────────
// Buffer configuration
// ───────────────────────────────

/// Comptime buffer sizing for a `Stream`. tls core is built on caller-owned
/// buffers; this is where that choice surfaces in the wrapper. The defaults
/// accept anything the core accepts (~67 KB client and server), which is the
/// right trade for a handful of connections and the wrong one for thousands.
pub const Config = struct {
    /// Transport staging for record framing. Must be at least
    /// `tls.RecordBuffer.min_storage` (one maximum-size wire record); the
    /// default holds a full record plus a straddling partial one.
    record_storage: usize = RecordBuffer.recommended_storage,
    /// Handshake-message reassembly for flights that span records (large
    /// certificate chains, fragmented ClientHello). `null` uses the core's
    /// recommended size for the role. Too small surfaces as
    /// `error.HandshakeBufferTooShort`.
    ///
    /// On a server this sizes the worker's `Scratch`, not the connection: the
    /// buffer is gone once the handshake finishes (#169).
    reassembly_storage: ?usize = null,
    /// Per-connection storage for a post-handshake handshake message split
    /// across records (KeyUpdate or NewSessionTicket, RFC 8446 §5.1). `null`
    /// keeps the compact client connection without extra storage and rejects
    /// a fragmented post-handshake message with `error.TlsProtocolError`
    /// (read side) or `error.UnexpectedEof` from the core session. The buffer
    /// must hold the pending fragment plus the next record when that record
    /// completes one message and starts another; it is appended whole.
    /// Client-side only.
    post_handshake_reassembly_storage: ?usize = null,
    /// Decrypted-plaintext look-ahead for the read side. This is the reader's
    /// buffer capacity, so it bounds `Io.Reader.peek(n)`, `takeInt`, and
    /// `takeDelimiterInclusive` line length: those return
    /// `error.StreamTooLong` (or assert) past it. Must be at least
    /// `tls.frame.max_plaintext_len` so one whole record always fits.
    read_buffer: usize = frame.max_plaintext_len,
    /// Maximum plaintext the write side stages before a record is drained.
    /// One `flush` of a full buffer is one TLS record; larger writes split
    /// across records. The Writer buffers inside the output record storage,
    /// so this size is capped at the negotiated RFC 8449 outbound fragment and
    /// does not add to the connection footprint.
    write_buffer: usize = frame.max_plaintext_len,
    /// Bytes reserved to retain the verified peer certificate chain for
    /// `info().peer_chain`. `null` (the default) does not retain it:
    /// `peer_chain` is empty and a client Stream is ~64 KB smaller. Set to
    /// `tls.ClientHandshake.recommended_handshake_storage` to hold any chain
    /// the core will accept. Client-side only.
    peer_chain_storage: ?usize = null,
    /// Bytes reserved to retain the verified client leaf certificate DER for
    /// `info().client_identity` on a server that requested client
    /// authentication. `null` (the default) verifies and discards the leaf:
    /// `client_identity` is null. Server-side only; a client Stream is
    /// unaffected. Too small for the presented leaf surfaces as
    /// `error.HandshakeBufferTooShort` from `accept`.
    client_identity_storage: ?usize = null,
};

// ───────────────────────────────
// Error sets
// ───────────────────────────────

/// Handshake failures, coarsened from the ~90-variant core sets. Each variant
/// says who is at fault and what a caller can do about it; the mapping is
/// `classify` below.
pub const ConnectError = error{
    /// The server certificate failed verification for a reason with no more
    /// specific error below. Malformed, unsupported, or policy-rejected.
    CertificateVerificationFailed,
    /// The leaf or an intermediate is past its `notAfter`.
    CertificateExpired,
    /// The leaf or an intermediate has not reached its `notBefore`. The peer's
    /// clock and yours disagree, or the certificate is not live yet.
    CertificateNotYetValid,
    /// No `dNSName` or `iPAddress` subjectAltName matched `Options.host`.
    CertificateHostMismatch,
    /// A certificate in the chain names an issuer that is not in the trust
    /// bundle, so the chain does not reach a configured anchor.
    CertificateIssuerNotFound,
    /// A signature in the chain, or the CertificateVerify signature, did not
    /// verify against the key that signed it.
    CertificateSignatureInvalid,
    /// A Finished MAC or record AEAD tag failed to verify. The peer could not
    /// prove possession of the negotiated keys.
    TlsDecryptError,
    /// The peer aborted the handshake with a fatal alert.
    TlsAlertReceived,
    /// The peer sent a malformed, unexpected, or illegal handshake message.
    HandshakeProtocolError,
    /// The peer sent a record longer than RFC 8446 §5.1 permits.
    RecordOverflow,
    /// This Stream's `Config` buffers cannot hold the peer's handshake. Raise
    /// `record_storage` / `reassembly_storage`.
    HandshakeBufferTooShort,
    /// Caller-supplied `Options` are unusable: ALPN list shape, host length,
    /// an out-of-range `record_size_limit`, an empty
    /// `client_credentials.cert_chain`, or a client signer whose scheme the
    /// server's CertificateRequest cannot carry.
    InvalidOptions,
    /// The libcrypto backend failed, a counter overflowed, or a tls-std
    /// invariant was violated. Not attributable to the peer.
    InternalError,
    /// `verify == .system_bundle` and the trust-store load could not allocate.
    OutOfMemory,
} || net.Stream.Reader.Error || net.Stream.Writer.Error || Io.Cancelable || Io.UnexpectedError;

pub const AcceptError = error{
    /// `Options.cert_chain` is empty, or the core rejected the credentials.
    MissingCredentials,
    /// The client sent no certificate when one was required, or one the
    /// policy cannot accept. A verified certificate that does not fit
    /// `Config.client_identity_storage` is `HandshakeBufferTooShort`, not
    /// this.
    ClientCertificateRejected,
    /// The client certificate failed verification for a reason with no more
    /// specific error below.
    CertificateVerificationFailed,
    /// The client certificate is past its `notAfter`.
    CertificateExpired,
    /// The client certificate has not reached its `notBefore`.
    CertificateNotYetValid,
    /// A certificate in the client's chain names an issuer that is not in the
    /// trust bundle.
    CertificateIssuerNotFound,
    /// A signature in the client's chain did not verify.
    CertificateSignatureInvalid,
    TlsDecryptError,
    TlsAlertReceived,
    HandshakeProtocolError,
    /// No overlap between the client's cipher suites and ours.
    UnsupportedCipherSuite,
    /// ALPN was offered by both sides with no overlap.
    NoApplicationProtocol,
    RecordOverflow,
    HandshakeBufferTooShort,
    InvalidOptions,
    InternalError,
} || net.Stream.Reader.Error || net.Stream.Writer.Error || Io.Cancelable || Io.UnexpectedError;

/// The real cause behind an `error.ReadFailed` from `reader()`. The
/// `Io.Reader` vtable can only carry `ReadFailed`, so cancellation, transport
/// failures, and TLS failures are indistinguishable through it; recover which
/// one happened with `Stream.readError()`. Same convention as
/// `std.Io.net.Stream.Reader.err`.
pub const ReadError = error{
    /// `abort` stopped the connection before the peer closed it.
    TlsAborted,
    /// The TX epoch is unusable after an encrypted record failed to reach the
    /// transport completely. This can surface while RX answers KeyUpdate.
    TxPoisoned,
    /// The peer sent a fatal alert.
    TlsAlertReceived,
    /// A record failed to authenticate: AEAD tag or MAC mismatch.
    TlsDecryptError,
    /// The peer sent a malformed, unexpected, or illegal record.
    TlsProtocolError,
    /// The peer sent a record longer than RFC 8446 §5.1 permits.
    RecordOverflow,
    /// The peer spent `max_idle_records_per_refill` records without producing
    /// application data. RFC 8446 §5.1 rate-limits zero-length fragments
    /// nowhere, so this bound is what keeps a read from never returning.
    IdleRecordFlood,
    /// Backend failure, counter overflow, or a broken invariant on our side.
    InternalError,
    // Writer errors are reachable from the read path: KeyUpdate responses are
    // written while servicing a read. RFC 8446 §4.6.3.
} || net.Stream.Reader.Error || net.Stream.Writer.Error || Io.Cancelable || Io.UnexpectedError;

/// The real cause behind an `error.WriteFailed` from `writer()`. Recover it
/// with `Stream.writeError()`.
const ControlWriteError = error{
    /// `abort` stopped the connection before the write completed.
    TlsAborted,
    /// An encrypted record failed to reach the transport completely. Its
    /// sequence number cannot be reused, so all later TX operations fail.
    TxPoisoned,
    /// The peer sent a malformed record, or application data was written
    /// before the handshake completed.
    TlsProtocolError,
    /// Backend failure, counter overflow, or a broken invariant on our side.
    InternalError,
} || net.Stream.Writer.Error || Io.Cancelable || Io.UnexpectedError;

pub const WriteError = ControlWriteError || error{
    /// The write side is already closed by `closeWrite` or `close`.
    TlsClosed,
};

/// Negotiated connection properties. Slices are borrowed and valid until
/// `deinit`.
pub const Info = struct {
    cipher_suite: tls.CipherSuite,
    /// Key-exchange group the handshake settled on. Compare against
    /// `tls.capabilities.hybrid_groups` to refuse a classical connection.
    group: tls.kex.NamedGroup,
    alpn: ?[]const u8,
    /// Verified peer certificates, leaf first. Empty unless
    /// `Config.peer_chain_storage` was set (client-side).
    peer_chain: []const []const u8,
    /// Verified client leaf certificate DER, server-side only, when client
    /// authentication was requested, the client presented a certificate, and
    /// `Config.client_identity_storage` was set. Null otherwise — including
    /// on a client Stream and after an optional client sent no certificate.
    client_identity: ?[]const u8,
    /// SHA-256 of the authenticated server leaf DER, client-side only.
    peer_fingerprint: ?tls.certificate.Fingerprint = null,
    /// SHA-256 of the authenticated client leaf DER, server-side only.
    client_fingerprint: ?tls.certificate.Fingerprint = null,
};

// ───────────────────────────────
// Transport helpers
// ───────────────────────────────

// `Io` has no unbuffered stream read/write on `net.Stream` itself; the hooks
// below are what `std.Io.net.Stream.Reader`/`Writer` call internally. Going
// straight to them keeps the record buffer as the only staging layer instead of
// copying through a second one.
//
// Zig 0.17 removed `VTable.netRead`/`netWrite`; the same two calls are
// `Io.operate` operations there. Probe the API, not the version.
const direct_stream_io = @hasField(Io.VTable, "netRead");

/// Read from a net.Stream into buf. Returns 0 on transport EOF.
fn transportRead(io: Io, handle: net.Socket.Handle, buf: []u8) net.Stream.Reader.Error!usize {
    var data: [1][]u8 = .{buf};
    if (comptime direct_stream_io) {
        return io.vtable.netRead(io.userdata, handle, &data);
    } else {
        const result = try io.operate(.{ .net_read = .{
            .socket_handle = handle,
            .data = &data,
        } });
        const read = try result.net_read;
        return read.data_len;
    }
}

/// Write all bytes to a net.Stream, looping on partial writes.
fn transportWriteAll(
    io: Io,
    handle: net.Socket.Handle,
    bytes: []const u8,
) net.Stream.Writer.Error!void {
    var rest = bytes;
    while (rest.len != 0) {
        const data: [1][]const u8 = .{rest};
        const n = if (comptime direct_stream_io)
            try io.vtable.netWrite(io.userdata, handle, "", &data, 1)
        else blk: {
            const result = try io.operate(.{ .net_write = .{
                .socket_handle = handle,
                .header = "",
                .data = &data,
                .splat = 1,
            } });
            break :blk try result.net_write;
        };
        rest = rest[n..];
    }
}

// ───────────────────────────────
// Core error classification
// ───────────────────────────────

fn mapClientHandshakeError(err: HandshakeError) ConnectError {
    // Client-credential faults are the caller's configuration, not the peer's
    // and not a buffer-sizing problem: a signer whose scheme the server never
    // offered, a signature larger than its scratch, or a chain that cannot fit
    // one record's plaintext (RFC 8446 §4.3.2, §5.2). `BufferTooShort` is
    // reachable on this path only from the credential flight — the wrapper's
    // own buffers are comptime-sized to the
    // core's needs — so it is pinned here rather than left in the generic
    // `.buffer` bucket, where it would misreport a bad `client_credentials`
    // as `HandshakeBufferTooShort`.
    switch (err) {
        error.SignatureSchemeNotOffered, error.BufferTooShort => return error.InvalidOptions,
        // A caller that reports why a connection was refused cannot recover
        // the cause from one opaque error, and the corrective action differs
        // per cause: renew the certificate, dial the right host, install the
        // anchor (#173). Only causes a caller can act on get their own name;
        // the rest stay in the bucket below.
        error.CertificateExpired => return error.CertificateExpired,
        error.CertificateNotYetValid => return error.CertificateNotYetValid,
        error.CertificateHostMismatch => return error.CertificateHostMismatch,
        error.CertificateIssuerNotFound,
        error.MissingTrustAnchor,
        => return error.CertificateIssuerNotFound,
        error.CertificateSignatureInvalid => return error.CertificateSignatureInvalid,
        else => {},
    }
    return switch (classify(err)) {
        .certificate => error.CertificateVerificationFailed,
        .decrypt => error.TlsDecryptError,
        .alert => error.TlsAlertReceived,
        .record_overflow => error.RecordOverflow,
        .buffer => error.HandshakeBufferTooShort,
        .options => error.InvalidOptions,
        .internal, .missing_credentials, .client_certificate => error.InternalError,
        // A client that reaches these got them from the server picking
        // something it was never offered — RFC 8446 §4.1.3 makes that
        // illegal_parameter, not a negotiation outcome.
        .protocol, .no_alpn, .unsupported_suite => error.HandshakeProtocolError,
    };
}

/// Post-handshake projection of the same table. Certificate and negotiation
/// classes are unreachable once connected, but they collapse to a peer-fault
/// bucket rather than getting a special case.
/// Every tls-std configuration allocates full record storage, so the limited-
/// buffer verdict cannot occur here. Keep that invariant at the framing seam.
fn nextRecord(rb: *RecordBuffer) HandshakeError!?[]u8 {
    return rb.next() catch |err| switch (err) {
        error.RecordExceedsStorage => unreachable,
        error.RecordTooLarge => error.RecordTooLarge,
        error.UnexpectedRecord => error.UnexpectedRecord,
    };
}

fn mapReadError(err: HandshakeError) ReadError {
    return switch (classify(err)) {
        .alert => error.TlsAlertReceived,
        .decrypt => error.TlsDecryptError,
        .record_overflow => error.RecordOverflow,
        .certificate,
        .protocol,
        .no_alpn,
        .unsupported_suite,
        => error.TlsProtocolError,
        .buffer,
        .options,
        .internal,
        .missing_credentials,
        .client_certificate,
        => error.InternalError,
    };
}

fn mapWriteError(err: HandshakeError) error{ TlsProtocolError, InternalError } {
    return switch (classify(err)) {
        .certificate,
        .protocol,
        .no_alpn,
        .unsupported_suite,
        .alert,
        .decrypt,
        .record_overflow,
        => error.TlsProtocolError,
        .buffer,
        .options,
        .internal,
        .missing_credentials,
        .client_certificate,
        => error.InternalError,
    };
}

fn mapServerHandshakeError(err: HandshakeError) AcceptError {
    switch (err) {
        // Same split as the client side. There is no host-mismatch arm here:
        // a server does not check a client's identity against a name.
        error.CertificateExpired => return error.CertificateExpired,
        error.CertificateNotYetValid => return error.CertificateNotYetValid,
        error.CertificateIssuerNotFound,
        error.MissingTrustAnchor,
        => return error.CertificateIssuerNotFound,
        error.CertificateSignatureInvalid => return error.CertificateSignatureInvalid,
        else => {},
    }
    return switch (classify(err)) {
        .certificate => error.CertificateVerificationFailed,
        .decrypt => error.TlsDecryptError,
        .alert => error.TlsAlertReceived,
        .protocol => error.HandshakeProtocolError,
        .record_overflow => error.RecordOverflow,
        .buffer => error.HandshakeBufferTooShort,
        .options => error.InvalidOptions,
        .internal => error.InternalError,
        .no_alpn => error.NoApplicationProtocol,
        .unsupported_suite => error.UnsupportedCipherSuite,
        .missing_credentials => error.MissingCredentials,
        .client_certificate => error.ClientCertificateRejected,
    };
}

// ───────────────────────────────
// Generic Stream
// ───────────────────────────────

/// The Reader vtable Error maps all TLS-specific failures to ReadFailed and
/// clean close_notify to EndOfStream, matching the Io.Reader contract.
const ReaderError = error{ ReadFailed, EndOfStream };
const WriterError = error{WriteFailed};

const Role = enum { client, server };

/// Records a peer may spend in one refill without producing application data.
///
/// RFC 8446 §5.1 permits zero-length `application_data` fragments as a
/// traffic-analysis countermeasure and puts no rate limit on them, so a peer
/// can otherwise keep a `read` call from ever returning. The core already caps
/// KeyUpdate and NewSessionTicket floods (`TooManyKeyUpdates`,
/// `TooManyNewSessionTickets`); this covers what it does not count.
const max_idle_records_per_refill = 64;

/// Client connection options. See `Client.connect`.
pub const ClientOptions = struct {
    /// SNI + certificate identity to verify: a DNS name, or an IPv4 or IPv6
    /// address literal to check against iPAddress SANs (RFC 9525 §6.2.1). An
    /// address literal sends no SNI, because RFC 6066 §3 forbids one in
    /// HostName. Required for real verification; null disables BOTH SNI and
    /// hostname verification (tls `host_name = null`).
    host: ?[]const u8 = null,
    /// Certificate verification policy. No default: a TLS client should not be
    /// able to skip this decision by omission.
    verify: Verify,
    /// ALPN protocols to offer (e.g. &.{ "h2", "http/1.1" }). Borrowed for the
    /// connection's life: `selectedAlpn` and `info()` reference the chosen
    /// entry.
    alpn: []const []const u8 = &.{},
    /// RFC 10024 hybrid supported-groups and initial key-share policy.
    /// Defaults to `.recommended`; borrowed slices must outlive the handshake.
    hybrid: tls.ClientHandshake.HybridPolicy = .recommended,
    /// Replaces supported_groups in the ClientHello, in order (RFC 8446 §4.2.7).
    /// Null advertises the hybrid policy's groups and every present keypair.
    /// Every entry in `key_share_groups` must appear here; a listed hybrid
    /// group must appear in `hybrid.supported_groups`. Borrowed for the
    /// handshake.
    advertised_groups: ?[]const tls.kex.NamedGroup = null,
    /// Replaces the ClientHello's key_share entries, in order (RFC 8446 §4.2.8).
    /// Null shares one entry per advertised group this client can key. Every
    /// listed group must be advertised, and a listed hybrid group must match
    /// `hybrid.initial_key_share`. Borrowed for the handshake.
    key_share_groups: ?[]const tls.kex.NamedGroup = null,
    /// RFC 8449 §4 — offer the largest TLSInnerPlaintext this client can
    /// receive, from 64 to 16,385 bytes. Null offers no limit (16,384-byte
    /// plaintext records).
    record_size_limit: ?u16 = null,
    /// Present this certificate chain (DER, leaf first) and sign
    /// CertificateVerify when the server sends a CertificateRequest. Without
    /// credentials the client sends an empty Certificate instead. An empty
    /// chain is rejected as `InvalidOptions` before any wire I/O. Borrowed
    /// for the handshake. RFC 8446 §4.4.2, §4.4.3.
    client_credentials: ?ClientCredentials = null,

    pub const ValidationError = tls.ClientHandshake.Config.ValidationError ||
        error{EmptyClientCertificateChain};

    fn requiresP384(self: ClientOptions) bool {
        if (self.hybrid.requiresP384()) return true;
        if (self.advertised_groups) |groups| {
            if (mem.findScalar(tls.kex.NamedGroup, groups, .secp384r1) != null) return true;
        }
        if (self.key_share_groups) |groups| {
            if (mem.findScalar(tls.kex.NamedGroup, groups, .secp384r1) != null) return true;
        }
        return false;
    }

    /// Validate local group, hybrid, and credential policy before socket creation.
    pub fn validate(self: ClientOptions) ValidationError!void {
        const keypairs: tls.ClientHandshake.KeyPairs = if (self.requiresP384())
            .initDeferredWithP384(.init(@splat(0)), .init(@splat(0)), .init(@splat(0)))
        else
            .initDeferred(.init(@splat(0)), .init(@splat(0)));
        const config: tls.ClientHandshake.Config = .{
            .keypairs = keypairs,
            .host_name = self.host,
            .now_sec = 0,
            .random = .zero,
            .alpn_protocols = self.alpn,
            .hybrid = self.hybrid,
            .advertised_groups = self.advertised_groups,
            .key_share_groups = self.key_share_groups,
            .record_size_limit = self.record_size_limit,
        };
        try config.validate();
        if (self.client_credentials) |credentials| {
            if (credentials.cert_chain.len == 0)
                return error.EmptyClientCertificateChain;
        }
    }
};

/// Server connection options. See `Server.accept`.
pub const ServerOptions = struct {
    /// Certificate chain, leaf first, DER. Borrowed for the connection's life.
    cert_chain: []const []const u8,
    /// Signer for CertificateVerify. Obtained from
    /// `var key: tls.signature.PrivateKey = try .fromP256Scalar(scalar);
    ///  defer key.deinit(); key.signer()` — the `PrivateKey` must outlive
    /// the handshake (caller-owned). Borrowed.
    signer: tls.signature.Signer,
    /// ALPN protocols supported. Borrowed.
    alpn: []const []const u8 = &.{},
    /// RFC 10024 hybrid groups accepted in server preference order. Defaults
    /// to both ML-KEM-768 hybrids, which need no extra keypair;
    /// `secp384r1_mlkem1024` stays opt-in because it requires one. `&.{}`
    /// disables hybrid negotiation. Borrowed for the handshake.
    hybrid_groups: []const tls.kex.NamedGroup = tls.capabilities.recommended_server_groups,
    /// Client-certificate authentication policy. Default `.none`. A non-none
    /// mode requires a `ClientTrust` decision — no system-bundle path, no
    /// separate insecure flag. RFC 8446 §4.4.2.
    client_auth: ClientAuth = .none,
    /// RFC 8449 §4 — the TLSInnerPlaintext limit advertised in
    /// EncryptedExtensions, from 64 to 16,385 bytes. Null advertises no limit
    /// and accepts the client's offered limit (or 16,384-byte plaintext
    /// records).
    record_size_limit: ?u16 = null,

    pub const ValidationError = tls.capabilities.HybridPolicyError ||
        error{ MissingCredentials, InvalidRecordSizeLimit };

    /// Validate local hybrid, credential, and record-size policy before socket
    /// acceptance.
    pub fn validate(self: ServerOptions) ValidationError!void {
        if (self.cert_chain.len == 0) return error.MissingCredentials;
        if (self.record_size_limit) |limit| {
            if (limit < 64 or limit > frame.max_plaintext_len + 1)
                return error.InvalidRecordSizeLimit;
        }
        try tls.capabilities.validateHybridGroups(.server, self.hybrid_groups);
    }
};

/// Per-worker scratch space for the server handshake: the engine and the
/// handshake reassembly buffer, neither of which a finished connection needs.
///
/// A slot table of thousands of idle connections carries one of these per
/// worker instead of one per slot (#169). Declare it once beside the accept
/// loop, sized by the connection type it serves:
///
///     var scratch: tls.Server.Scratch = .init;
///     try conn.accept(io, sock, options, &scratch);
///
/// A worker runs one handshake at a time, which is what a blocking accept loop
/// already does. `accept` reinitializes both buffers on entry and leaves the
/// engine consumed on exit, so the same scratch serves connection after
/// connection.
pub fn HandshakeScratch(comptime reassembly_storage: usize) type {
    return struct {
        const Self = @This();

        hs: tls.ServerHandshake = undefined,
        /// Handshake-message reassembly for the handshake that is running now.
        /// Sized by `Config.reassembly_storage` on the connection it serves;
        /// nothing reads it once the connection is established.
        reassembly: tls.Array(reassembly_storage) = .empty,
        /// Client leaf public key retained between Certificate and
        /// CertificateVerify when client authentication is configured.
        leaf_key: tls.Array(tls.ServerHandshake.leaf_key_storage_len) = .empty,

        pub const init: Self = .{};
    };
}

/// Per-worker scratch space for the client handshake: the engine and the
/// handshake reassembly buffer, neither of which a finished connection needs.
///
/// Declare one beside the connect loop, sized by the connection type it
/// serves:
///
///     var scratch: tls.Client.Scratch = .init;
///     try conn.connect(io, sock, options, &scratch);
///
/// `connect` reinitializes both buffers on entry and extracts the compact
/// `EstablishedClientSession` on exit, so the same scratch serves connection
/// after connection.
pub fn ClientHandshakeScratch(comptime reassembly_storage: usize) type {
    return struct {
        const Self = @This();

        hs: tls.ClientHandshake = undefined,
        /// Handshake-message reassembly for the handshake that is running now.
        /// Sized by `Config.reassembly_storage` on the connection it serves;
        /// nothing reads it once the connection is established.
        reassembly: tls.Array(reassembly_storage) = .empty,
        /// Leaf public key retained between Certificate and CertificateVerify.
        leaf_key: tls.Array(tls.ClientHandshake.leaf_key_storage_len) = .empty,

        pub const init: Self = .{};
    };
}

/// The engine a `tls_std` server connection drives.
///
/// During the handshake it borrows the worker's `HandshakeScratch`. On
/// completion `accept` swaps in the compact session, so the connection's slot
/// no longer contains a handshake engine.
///
/// Both arms answer the connected-state methods, so the record loop never
/// branches on phase. The handshake-only methods assert they are in the first
/// arm; a connection that has not handshaken cannot reach the record loop.
pub const ServerEngine = union(enum) {
    handshaking: *tls.ServerHandshake,
    established: Connected,

    pub const Connected = struct {
        session: tls.EstablishedSession,
        /// Captured at extraction. `EstablishedSession` does not carry them,
        /// and `Info` must not change shape when the engine is swapped.
        alpn: ?[]const u8,
        cipher_suite: tls.CipherSuite,
        /// Borrowed from the connection's identity storage, which outlives it.
        client_identity: ?[]const u8,
        client_fingerprint: ?tls.certificate.Fingerprint = null,
    };

    pub const OutBuffer = tls.ServerHandshake.OutBuffer;
    pub const Storage = tls.ServerHandshake.Storage;
    pub const KeyUpdateRequest = tls.ServerHandshake.KeyUpdateRequest;
    pub const ReceiveEvent = tls.ServerHandshake.ReceiveEvent;
    pub const ReceiveError = tls.ServerHandshake.ReceiveError;
    pub const SendError = tls.ServerHandshake.SendError;
    pub const AlertError = tls.ServerHandshake.AlertError;
    pub const HandleError = tls.ServerHandshake.HandleError;
    pub const Event = tls.ServerHandshake.Event;

    /// The handshake arm. Every caller is on the handshake path; the assert is
    /// the invariant, not input validation.
    fn handshakeEngine(self: *ServerEngine) *tls.ServerHandshake {
        assert(self.* == .handshaking);
        return self.handshaking;
    }

    pub fn useHandshakeBuffer(self: *ServerEngine, storage: []u8) void {
        self.handshakeEngine().bindStorage(.{ .reassembly = storage });
    }

    pub fn useClientCertificateBuffer(self: *ServerEngine, storage: []u8) void {
        self.handshakeEngine().bindStorage(.{ .client_certificate = storage });
    }

    pub fn isConnected(self: *const ServerEngine) bool {
        return switch (self.*) {
            .handshaking => |hs| hs.isConnected(),
            .established => true,
        };
    }

    pub fn handleRecord(
        self: *ServerEngine,
        record: []u8,
        out: []u8,
    ) HandleError!Event {
        return self.handshakeEngine().handleRecord(record, out);
    }

    pub fn sendServerFlightBuffered(
        self: *ServerEngine,
        out: *tls.ServerHandshake.FlightBuffer,
    ) tls.ServerHandshake.FlightError!?[]u8 {
        return self.handshakeEngine().sendServerFlightBuffered(out);
    }

    pub fn receiveRecord(
        self: *ServerEngine,
        record: []u8,
    ) ReceiveError!ReceiveEvent {
        return switch (self.*) {
            .handshaking => |hs| hs.receiveRecord(record),
            // Same event type and error set: the connected record path is
            // shared code in the core, not a second implementation.
            .established => |*c| c.session.receive(record),
        };
    }

    pub fn completeWrite(self: *ServerEngine) void {
        switch (self.*) {
            .handshaking => |hs| hs.completeWrite(),
            .established => |*c| c.session.completeWrite(),
        }
    }

    pub fn maxOutboundPlaintext(self: *const ServerEngine) usize {
        return switch (self.*) {
            .handshaking => |hs| hs.maxOutboundPlaintext(),
            .established => |c| c.session.maxOutboundPlaintext(),
        };
    }

    /// RFC 8446 §5.5 — true when the TX key is one application record away
    /// from its AEAD usage limit, so the writer rekeys before that record.
    pub fn txKeyUpdateDue(self: *const ServerEngine) bool {
        return switch (self.*) {
            .handshaking => |hs| hs.isConnected() and hs.txKeyUpdateDue(),
            .established => |c| c.session.txKeyUpdateDue(),
        };
    }

    pub fn sendApplicationData(
        self: *ServerEngine,
        plaintext: []const u8,
        out: []u8,
    ) SendError![]const u8 {
        return switch (self.*) {
            .handshaking => |hs| hs.sendApplicationData(plaintext, out),
            .established => |*c| c.session.sendApplicationData(plaintext, out),
        };
    }

    pub fn sendPreparedApplicationData(
        self: *ServerEngine,
        plaintext_len: usize,
        out: []u8,
    ) SendError![]const u8 {
        return switch (self.*) {
            .handshaking => |hs| hs.sendPreparedApplicationData(plaintext_len, out),
            .established => |*c| c.session.sendPreparedApplicationData(plaintext_len, out),
        };
    }

    pub fn sendKeyUpdate(
        self: *ServerEngine,
        out: []u8,
        request: KeyUpdateRequest,
    ) SendError![]const u8 {
        return switch (self.*) {
            .handshaking => |hs| hs.sendKeyUpdate(out, request),
            .established => |*c| c.session.sendKeyUpdate(out, request),
        };
    }

    pub fn sendAlert(
        self: *ServerEngine,
        description: alert.Description,
        out: []u8,
    ) AlertError![]const u8 {
        return switch (self.*) {
            .handshaking => |hs| hs.sendAlert(description, out),
            .established => |*c| c.session.sendAlert(description, out),
        };
    }

    pub fn selectedAlpnProtocol(self: *const ServerEngine) ?[]const u8 {
        return switch (self.*) {
            .handshaking => |hs| hs.selectedAlpnProtocol(),
            .established => |c| c.alpn,
        };
    }

    pub fn cipherSuite(self: *const ServerEngine) tls.CipherSuite {
        return switch (self.*) {
            .handshaking => |hs| hs.cipherSuite(),
            .established => |c| c.cipher_suite,
        };
    }

    /// The key-exchange group this connection settled on, or null before a
    /// ServerHello exists. It survives `extractEstablished`.
    pub fn negotiatedGroup(self: *const ServerEngine) ?tls.kex.NamedGroup {
        return switch (self.*) {
            .handshaking => |hs| hs.negotiatedGroup(),
            .established => |c| c.session.negotiatedGroup(),
        };
    }

    pub fn clientCertificateDer(self: *const ServerEngine) ?[]const u8 {
        return switch (self.*) {
            .handshaking => |hs| hs.clientCertificateDer(),
            .established => |c| c.client_identity,
        };
    }

    pub fn clientCertificateFingerprint(self: *const ServerEngine) ?tls.certificate.Fingerprint {
        return switch (self.*) {
            .handshaking => |hs| hs.clientCertificateFingerprint(),
            .established => |c| c.client_fingerprint,
        };
    }

    /// Swap the handshake engine for the compact session. Called once, by
    /// `accept`, after the handshake completes and after ticket policy is
    /// settled: `EstablishedSession` cannot issue NewSessionTickets, so a
    /// ticket owed at this point would be silently lost (RFC 8446 §4.6.1).
    pub fn extractEstablished(self: *ServerEngine) void {
        const hs = self.handshakeEngine();
        assert(hs.isConnected());
        // Verification is done, so the caller's trust bundle is no longer
        // borrowed. Dropping it here means the husk already holds no pointer
        // into caller memory by the time it is deinited.
        hs.core.client_auth.verification.bundle = null;
        // Read the metadata first: extraction wipes the moved-from keys, and
        // these three are the whole of what `Info` reports afterwards.
        const alpn = hs.selectedAlpnProtocol();
        const suite = hs.cipherSuite();
        const identity = hs.clientCertificateDer();
        const fingerprint = hs.clientCertificateFingerprint();
        self.* = .{ .established = .{
            .session = hs.extractEstablished(),
            .alpn = alpn,
            .cipher_suite = suite,
            .client_identity = identity,
            .client_fingerprint = fingerprint,
        } };
    }

    /// The scratch owns the handshake engine: `accept` deinits it. A connection
    /// torn down mid-handshake must not deinit an engine it does not own.
    pub fn deinit(self: *ServerEngine) void {
        switch (self.*) {
            .handshaking => {},
            .established => |*c| c.session.deinit(),
        }
        self.* = undefined;
    }
};

/// The engine a `tls_std` client connection drives.
///
/// During the handshake it borrows the worker's `ClientHandshakeScratch`. On
/// completion `connect` swaps in the compact session, so the connection's slot
/// no longer contains a handshake engine or its reassembly buffer.
///
/// Both arms answer the connected-state methods, so the record loop never
/// branches on phase. The handshake-only methods assert they are in the first
/// arm; a connection that has not handshaken cannot reach the record loop.
pub fn ClientEngine(comptime retain_peer_chain: bool) type {
    return union(enum) {
        const Self = @This();

        handshaking: *tls.ClientHandshake,
        established: Connected,

        pub const Connected = struct {
            session: tls.EstablishedClientSession,
            /// Captured at extraction. `EstablishedClientSession` does not
            /// carry them, and `Info` must not change shape when the engine is
            /// swapped.
            alpn: ?[]const u8,
            cipher_suite: tls.CipherSuite,
            /// Verified peer certificates, leaf first: slices into the
            /// connection's peer-chain storage, empty unless
            /// `Config.peer_chain_storage` was set.
            peer_chain: if (retain_peer_chain) tls.ClientHandshake.PeerChain else void,
            peer_fingerprint: ?tls.certificate.Fingerprint = null,
        };

        pub const OutBuffer = tls.ClientHandshake.OutBuffer;
        pub const KeyUpdateRequest = tls.ClientHandshake.KeyUpdateRequest;
        pub const ReceiveEvent = tls.ClientHandshake.ReceiveEvent;
        pub const ReceiveError = tls.ClientHandshake.ReceiveError;
        pub const SendError = tls.ClientHandshake.SendError;
        pub const AlertError = tls.ClientHandshake.AlertError;
        pub const HandleError = tls.ClientHandshake.HandleError;
        pub const Event = tls.ClientHandshake.Event;

        fn handshakeEngine(self: *Self) *tls.ClientHandshake {
            assert(self.* == .handshaking);
            return self.handshaking;
        }

        /// The handshake arm. Every handshake caller is in the first arm; the
        /// assert is the invariant, not input validation.
        pub fn bindStorage(self: *Self, storage: tls.ClientHandshake.StorageBinding) void {
            self.handshakeEngine().bindStorage(storage);
        }

        /// Bind the extracted session's post-handshake reassembly storage.
        /// `connect` calls this after extraction so the compact session never
        /// borrows the worker's handshake scratch.
        pub fn bindPostHandshakeStorage(self: *Self, storage: []u8) void {
            switch (self.*) {
                .handshaking => unreachable,
                .established => |*c| c.session.bindPostHandshakeStorage(storage),
            }
        }

        pub fn start(self: *Self, out: []u8) tls.ClientHandshake.StartError![]const u8 {
            return self.handshakeEngine().start(out);
        }

        pub fn isConnected(self: *const Self) bool {
            return switch (self.*) {
                .handshaking => |hs| hs.isConnected(),
                .established => true,
            };
        }

        pub fn handleRecord(self: *Self, record: []u8, out: []u8) HandleError!Event {
            return self.handshakeEngine().handleRecord(record, out);
        }

        pub fn receiveRecord(self: *Self, record: []u8) ReceiveError!ReceiveEvent {
            return switch (self.*) {
                .handshaking => |hs| hs.receiveRecord(record),
                // Same event type and error set: the connected record path is
                // shared code in the core, not a second implementation.
                .established => |*c| c.session.receive(record),
            };
        }

        pub fn completeWrite(self: *Self) void {
            switch (self.*) {
                .handshaking => |hs| hs.completeWrite(),
                .established => |*c| c.session.completeWrite(),
            }
        }

        pub fn maxOutboundPlaintext(self: *const Self) usize {
            return switch (self.*) {
                .handshaking => |hs| hs.maxOutboundPlaintext(),
                .established => |c| c.session.maxOutboundPlaintext(),
            };
        }

        /// RFC 8446 §5.5 — true when the TX key is one application record away
        /// from its AEAD usage limit, so the writer rekeys before that record.
        pub fn txKeyUpdateDue(self: *const Self) bool {
            return switch (self.*) {
                .handshaking => |hs| hs.isConnected() and hs.txKeyUpdateDue(),
                .established => |c| c.session.txKeyUpdateDue(),
            };
        }

        pub fn sendApplicationData(
            self: *Self,
            plaintext: []const u8,
            out: []u8,
        ) SendError![]const u8 {
            return switch (self.*) {
                .handshaking => |hs| hs.sendApplicationData(plaintext, out),
                .established => |*c| c.session.sendApplicationData(plaintext, out),
            };
        }

        pub fn sendPreparedApplicationData(
            self: *Self,
            plaintext_len: usize,
            out: []u8,
        ) SendError![]const u8 {
            return switch (self.*) {
                .handshaking => |hs| hs.sendPreparedApplicationData(plaintext_len, out),
                .established => |*c| c.session.sendPreparedApplicationData(plaintext_len, out),
            };
        }

        pub fn sendKeyUpdate(
            self: *Self,
            out: []u8,
            request: KeyUpdateRequest,
        ) SendError![]const u8 {
            return switch (self.*) {
                .handshaking => |hs| hs.sendKeyUpdate(out, request),
                .established => |*c| c.session.sendKeyUpdate(out, request),
            };
        }

        pub fn sendAlert(
            self: *Self,
            description: alert.Description,
            out: []u8,
        ) AlertError![]const u8 {
            return switch (self.*) {
                .handshaking => |hs| hs.sendAlert(description, out),
                .established => |*c| c.session.sendAlert(description, out),
            };
        }

        pub fn selectedAlpnProtocol(self: *const Self) ?[]const u8 {
            return switch (self.*) {
                .handshaking => |hs| hs.selectedAlpnProtocol(),
                .established => |c| c.alpn,
            };
        }

        pub fn cipherSuite(self: *const Self) tls.CipherSuite {
            return switch (self.*) {
                .handshaking => |hs| hs.cipherSuite(),
                .established => |c| c.cipher_suite,
            };
        }

        /// The key-exchange group this connection settled on, or null before a
        /// ServerHello exists. It survives `extractEstablished`.
        pub fn negotiatedGroup(self: *const Self) ?tls.kex.NamedGroup {
            return switch (self.*) {
                .handshaking => |hs| hs.negotiatedGroup(),
                .established => |c| c.session.negotiatedGroup(),
            };
        }

        pub fn peerCertificateChain(self: *const Self) []const []const u8 {
            return switch (self.*) {
                .handshaking => |hs| hs.peerCertificateChain(),
                // Pointer capture: the returned slice borrows the live table
                // inside the union, not a copy made for the switch.
                .established => |*c| if (retain_peer_chain) c.peer_chain.constSlice() else &.{},
            };
        }

        pub fn peerCertificateFingerprint(self: *const Self) ?tls.certificate.Fingerprint {
            return switch (self.*) {
                .handshaking => |hs| hs.peerCertificateFingerprint(),
                .established => |c| c.peer_fingerprint,
            };
        }

        /// Swap the handshake engine for the compact session. Called once, by
        /// `connect`, after the client Finished authenticated the server.
        pub fn extractEstablished(self: *Self) void {
            const hs = self.handshakeEngine();
            assert(hs.isConnected());
            // Read the metadata first: extraction wipes the moved-from keys,
            // and these are the whole of what `Info` reports afterwards.
            var connected: Connected = .{
                .session = undefined,
                .alpn = hs.selectedAlpnProtocol(),
                .cipher_suite = hs.cipherSuite(),
                .peer_chain = if (retain_peer_chain) .empty else {},
                .peer_fingerprint = hs.peerCertificateFingerprint(),
            };
            // The union assignment copies this staging local into `self`;
            // wipe the local copy so live traffic secrets and inline AEAD key
            // material do not linger on the stack after extraction.
            defer crypto.secureZero(u8, mem.asBytes(&connected));
            if (retain_peer_chain) {
                for (hs.peerCertificateChain()) |der|
                    connected.peer_chain.appendAssumeCapacity(der);
            }
            connected.session = hs.extractEstablished();
            self.* = .{ .established = connected };
        }

        /// The scratch owns the handshake engine: `connect` deinits it. A
        /// connection torn down mid-handshake must not deinit an engine it
        /// does not own.
        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .handshaking => {},
                .established => |*c| c.session.deinit(),
            }
            self.* = undefined;
        }
    };
}

fn StreamImpl(comptime Hs: type, comptime role: Role, comptime config: Config) type {
    comptime {
        if (config.record_storage < RecordBuffer.min_storage) @compileError(
            "Config.record_storage must be at least tls.RecordBuffer.min_storage",
        );
        if (config.read_buffer < frame.max_plaintext_len) @compileError(
            "Config.read_buffer must be at least tls.frame.max_plaintext_len",
        );
        if (config.write_buffer == 0) @compileError("Config.write_buffer must be nonzero");
    }

    const Flag = enum(u4) {
        /// close_notify received, or the transport hit EOF: reads are done.
        rx_closed,
        /// close_notify sent: writes are done.
        tx_closed,
        /// Socket released and buffers zeroed.
        closed,
        /// `abort` requested transport shutdown.
        aborted,
        /// RX received KeyUpdate(update_requested), but TX has not answered.
        tx_update_pending,
        /// An encrypted record did not reach the transport completely.
        tx_poisoned,
        /// A reader vtable call is active.
        rx_busy,
        /// A writer vtable call is active.
        tx_busy,
        /// A fatal TLS record error was latched from the read path: the mapped
        /// alert was sent and both directions refuse further work (RFC 8446
        /// §6.2). Kept after `aborted`/`tx_poisoned` so existing bit positions
        /// stay stable.
        failed,
    };

    const RecordStorage = tls.Array(config.record_storage);
    // The reassembly size the role needs. Both roles keep it in the worker's
    // `Scratch`; the connection extracts the compact session on completion.
    const reassembly_storage = config.reassembly_storage orelse Hs.Storage.capacity;
    const ReadStorage = tls.Array(config.read_buffer);
    // One wire record: the Writer buffers plaintext in `out[header_len..]` and
    // `sendPreparedApplicationData` encrypts it in place, appending the
    // content-type byte and AEAD tag inside the same storage.
    const OutStorage = tls.Array(frame.max_wire_record_len);
    // Largest post-handshake control record: an encrypted KeyUpdate (5-byte
    // record header + 5-byte handshake message + content type + 16-byte tag).
    // Control records never touch `out`, so a concurrent reader cannot clobber
    // plaintext the Writer has staged there.
    const control_record_storage = tls.RecordLayer.overhead + tls.handshake.key_update_total_len;

    const retain_peer_chain = role == .client and config.peer_chain_storage != null;
    const PeerChainStorage = if (retain_peer_chain)
        tls.Array(config.peer_chain_storage.?)
    else
        void;

    const retain_client_identity = role == .server and config.client_identity_storage != null;
    const ClientIdentityStorage = if (retain_client_identity)
        tls.Array(config.client_identity_storage.?)
    else
        void;

    const retain_post_handshake_reassembly = role == .client and
        config.post_handshake_reassembly_storage != null;
    const PostHandshakeReassemblyStorage = if (retain_post_handshake_reassembly)
        tls.Array(config.post_handshake_reassembly_storage.?)
    else
        void;

    // A client connection drives `ClientEngine`; a server drives `ServerEngine`.
    const Engine = if (role == .client) ClientEngine(retain_peer_chain) else Hs;

    return struct {
        const Self = @This();
        const ReaderEvent = union(enum) {
            application_data: []const u8,
            key_update: Hs.KeyUpdateRequest,
            none,
            closed,
        };

        // The roles share one ReceiveEvent shape, so one switch covers both.
        // Only a client can be handed a NewSessionTicket (RFC 8446 §4.6.1);
        // this wrapper does not surface tickets, so it drops them.
        fn normalizeReaderEvent(event: Hs.ReceiveEvent) ReaderEvent {
            return switch (event) {
                .application_data => |data| .{ .application_data = data },
                .key_update => |request| .{ .key_update = request },
                .new_session_ticket, .none => .none,
                .closed => .closed,
            };
        }

        pub const Handshake = Hs;
        pub const Options = if (role == .client) ClientOptions else ServerOptions;
        /// The worker scratch a `connect` or `accept` call needs. One per worker.
        pub const Scratch = if (role == .server)
            HandshakeScratch(reassembly_storage)
        else
            ClientHandshakeScratch(reassembly_storage);
        /// The `Config` this Stream type was instantiated with.
        pub const buffers = config;

        sock: net.Stream,
        io: Io,
        hs: Engine,
        storage: RecordStorage,
        rb: RecordBuffer,
        out: OutStorage,
        control_out: [control_record_storage]u8,
        read_storage: ReadStorage = .empty,
        peer_chain_storage: PeerChainStorage = if (retain_peer_chain) .empty else {},
        client_identity_storage: ClientIdentityStorage = if (retain_client_identity) .empty else {},
        post_handshake_reassembly_storage: PostHandshakeReassemblyStorage =
            if (retain_post_handshake_reassembly) .empty else {},
        /// Decrypted application data from the current record that has not been
        /// handed to the caller yet. Slices into `storage`, which `rb.next()`
        /// and `rb.writable()` invalidate — so the record loop must not run
        /// while this is non-empty.
        pending: []const u8 = &.{},
        reader_impl: Reader,
        writer_impl: Writer,
        state: std.atomic.Value(u16) = .init(0),
        tx_mutex: Io.Mutex = .init,
        /// Set by `finishInit` to catch a moved or copied Stream. `rb` and both
        /// `Io` interfaces point into this struct, so relocating the value
        /// silently corrupts memory. Checked with `assert`, so it costs nothing
        /// in fast mode.
        pinned: *const Self = undefined,
        fn assertPinned(s: *const Self) void {
            assert(s.pinned == s);
        }

        fn flagMask(flag: Flag) u16 {
            return @as(u16, 1) << @backingInt(flag);
        }

        fn hasFlag(s: *const Self, flag: Flag) bool {
            return s.state.load(.acquire) & flagMask(flag) != 0;
        }

        fn setFlag(s: *Self, flag: Flag) void {
            _ = s.state.fetchOr(flagMask(flag), .acq_rel);
        }

        fn clearFlag(s: *Self, flag: Flag) void {
            _ = s.state.fetchAnd(~flagMask(flag), .release);
        }

        fn acquireHalf(s: *Self, flag: Flag) void {
            assert(flag == .rx_busy or flag == .tx_busy);
            const previous = s.state.fetchOr(flagMask(flag), .acq_rel);
            assert(previous & flagMask(flag) == 0);
        }

        fn releaseHalf(s: *Self, flag: Flag) void {
            assert(s.hasFlag(flag));
            s.clearFlag(flag);
        }

        /// True once no further application data can be sent: `close_notify`
        /// went out, or the whole connection was torn down. RFC 8446 §6.1 lets
        /// each direction close independently, which is why this is one of two.
        fn writeClosed(s: *const Self) bool {
            return s.hasFlag(.tx_closed) or s.hasFlag(.closed);
        }

        /// True once no further application data can arrive: the peer's
        /// `close_notify` landed, the transport hit EOF, or the connection was
        /// torn down.
        fn readClosed(s: *const Self) bool {
            return s.hasFlag(.rx_closed) or s.hasFlag(.closed);
        }

        pub const Reader = struct {
            interface: Io.Reader,
            /// The cause behind the most recent `error.ReadFailed`. Only
            /// meaningful after the interface returned one; never cleared, like
            /// `std.Io.net.Stream.Reader.err`. Read it via `readError()`.
            err: ?ReadError = null,

            pub fn init(s: *Self) Reader {
                return .{
                    .interface = .{
                        .vtable = &.{ .stream = streamImpl, .readVec = readVecImpl },
                        .buffer = &s.read_storage.data,
                        .seek = 0,
                        .end = 0,
                    },
                };
            }

            /// Copy decrypted application data into `io_w`, driving the record
            /// loop when nothing is pending.
            ///
            /// This honors the `Io.Reader.stream` contract instead of
            /// repointing `io_r.buffer` at the record in place. Repointing is
            /// tempting — it removes the copy — but it makes the reader's
            /// capacity equal to the current record's length, which breaks
            /// every stdlib path that buffers across records: `peek`,
            /// `takeInt`, `takeDelimiterInclusive` and friends either assert or
            /// silently drop the unconsumed tail. Writing through `io_w` keeps
            /// the one copy the caller's destination needs anyway, and
            /// `stream`-to-a-writer still moves record bytes straight to the
            /// sink.
            fn streamImpl(
                io_r: *Io.Reader,
                io_w: *Io.Writer,
                limit: Io.Limit,
            ) Io.Reader.StreamError!usize {
                const r: *Reader = @alignCast(@fieldParentPtr("interface", io_r));
                const s: *Self = @alignCast(@fieldParentPtr("reader_impl", r));
                s.assertPinned();
                s.acquireHalf(.rx_busy);
                defer s.releaseHalf(.rx_busy);

                if (s.hasFlag(.aborted)) return s.failRead(error.TlsAborted);
                if (s.pending.len == 0) s.pending = try nextApplicationData(s);
                // A short or zero-length write leaves the remainder pending for
                // the next call; nothing is dropped on error either, because
                // `pending` only advances by what was accepted.
                const n = io_w.write(limit.sliceConst(s.pending)) catch |err| {
                    // WriteFailed here is the destination's problem, not ours,
                    // so it is passed through without touching `err`.
                    return err;
                };
                s.pending = s.pending[n..];
                return n;
            }

            /// Fill caller slices directly instead of letting the default
            /// implementation fill `Reader.buffer` and return zero. One read
            /// stays bounded by the current record, as it is in `streamImpl`.
            fn readVecImpl(io_r: *Io.Reader, data: [][]u8) ReaderError!usize {
                // A zero-length first slice is the caller asking for the
                // reader's own buffer, as the Io.Reader contract specifies.
                if (data[0].len == 0) return Io.Reader.defaultReadVec(io_r, data);

                const r: *Reader = @alignCast(@fieldParentPtr("interface", io_r));
                const s: *Self = @alignCast(@fieldParentPtr("reader_impl", r));
                s.assertPinned();
                s.acquireHalf(.rx_busy);
                defer s.releaseHalf(.rx_busy);

                if (s.hasFlag(.aborted)) return s.failRead(error.TlsAborted);
                if (s.pending.len == 0) s.pending = try nextApplicationData(s);

                var copied: usize = 0;
                for (data) |destination| {
                    if (s.pending.len == 0) break;
                    const n = @min(destination.len, s.pending.len);
                    @memcpy(destination[0..n], s.pending[0..n]);
                    s.pending = s.pending[n..];
                    copied += n;
                }
                return copied;
            }

            /// Drive the record loop until the peer sends application data.
            /// Post-handshake control records (KeyUpdate, NewSessionTicket) are
            /// handled here and never surface to the caller. `EndOfStream` is a
            /// clean `close_notify` or a transport EOF without one.
            fn nextApplicationData(s: *Self) ReaderError![]const u8 {
                assert(s.pending.len == 0);
                // A fatal TLS record error is latched: later reads report the
                // same cause instead of continuing with the next record.
                if (s.hasFlag(.failed))
                    return s.failRead(s.reader_impl.err orelse error.TlsProtocolError);
                // RFC 8446 §6.1 — after close_notify or close(), reads end.
                if (s.readClosed()) return error.EndOfStream;

                var idle: usize = 0;
                while (true) {
                    while (true) {
                        const record = (nextRecord(&s.rb) catch |err|
                            return s.failTlsRead(err)) orelse break;
                        if (idle == max_idle_records_per_refill)
                            return s.failRead(error.IdleRecordFlood);
                        idle += 1;
                        const ev = s.hs.receiveRecord(record) catch |err| {
                            return s.failTlsRead(err);
                        };
                        switch (normalizeReaderEvent(ev)) {
                            .none => continue,
                            .key_update => |request| {
                                if (request == .update_requested) {
                                    // Publish before waiting for the TX lease.
                                    // A writer that owns the lease already is
                                    // the previous record in wire order.
                                    s.setFlag(.tx_update_pending);
                                    s.flushRequestedKeyUpdate() catch |err|
                                        return s.failRead(err);
                                }
                                continue;
                            },
                            .closed => {
                                s.setFlag(.rx_closed);
                                return error.EndOfStream;
                            },
                            .application_data => |app_data| {
                                // RFC 8446 §5.1 — zero-length app-data
                                // fragments are legal and carry no bytes.
                                if (app_data.len == 0) continue;
                                return app_data;
                            },
                        }
                    }

                    const n = transportRead(
                        s.io,
                        s.sock.socket.handle,
                        s.rb.writable(),
                    ) catch |err| {
                        if (s.hasFlag(.aborted)) return s.failRead(error.TlsAborted);
                        return s.failRead(err);
                    };
                    if (n == 0) {
                        if (s.hasFlag(.aborted)) return s.failRead(error.TlsAborted);
                        s.setFlag(.rx_closed);
                        return error.EndOfStream;
                    }
                    s.rb.advance(n);
                }
            }
        };

        pub const Writer = struct {
            interface: Io.Writer,
            /// The cause behind the most recent `error.WriteFailed`. Only
            /// meaningful after the interface returned one; never cleared.
            /// Read it via `writeError()`.
            err: ?WriteError = null,

            pub fn init(s: *Self) Writer {
                _ = s;
                return .{
                    .interface = .{
                        .vtable = &.{ .drain = drainImpl, .rebase = rebaseImpl },
                        // `connect`/`accept` point this at the plaintext slice
                        // of `out` once the handshake fixes the RFC 8449 limit.
                        .buffer = &.{},
                    },
                };
            }
        };

        /// Borrowed `*Io.Reader` for one reader task. It can run concurrently
        /// with the single writer task.
        pub fn reader(s: *Self) *Io.Reader {
            s.assertPinned();
            return &s.reader_impl.interface;
        }

        /// Borrowed `*Io.Writer` for one writer task. It can run concurrently
        /// with the single reader task.
        pub fn writer(s: *Self) *Io.Writer {
            s.assertPinned();
            return &s.writer_impl.interface;
        }

        /// Why the last read failed. `Io.Reader` collapses every failure into
        /// `error.ReadFailed`, so cancellation (`error.Canceled`), a dead
        /// transport, and a TLS failure are otherwise indistinguishable. Call
        /// this after `ReadFailed`; the value is stale at any other time. Read
        /// it from the reader task or after that task joins.
        ///
        ///     r.fillMore() catch |err| switch (err) {
        ///         error.EndOfStream => {},           // clean close_notify
        ///         error.ReadFailed => switch (conn.readError().?) {
        ///             error.Canceled => {},           // task was cancelled
        ///             error.TlsDecryptError => {},    // record failed to auth
        ///             else => {},
        ///         },
        ///     };
        pub fn readError(s: *const Self) ?ReadError {
            return s.reader_impl.err;
        }

        /// Why the last write failed. Same contract as `readError`. Read it
        /// from the writer task or after that task joins.
        pub fn writeError(s: *const Self) ?WriteError {
            return s.writer_impl.err;
        }

        /// The underlying socket handle, for readiness multiplexing (`poll`,
        /// `epoll`, `kqueue`) or kTLS setup. Reading or writing it directly
        /// desynchronizes the record layer.
        pub fn socketHandle(s: *const Self) net.Socket.Handle {
            s.assertPinned();
            return s.sock.socket.handle;
        }

        /// ALPN protocol selected by the peer, or null. Valid after handshake.
        pub fn selectedAlpn(s: *const Self) ?[]const u8 {
            s.assertPinned();
            return s.hs.selectedAlpnProtocol();
        }

        /// Negotiated connection properties. Valid after connect or accept.
        pub fn info(s: *const Self) Info {
            s.assertPinned();
            return .{
                .cipher_suite = s.hs.cipherSuite(),
                .group = s.hs.negotiatedGroup().?,
                .alpn = s.hs.selectedAlpnProtocol(),
                .peer_chain = if (retain_peer_chain) s.hs.peerCertificateChain() else &.{},
                // The core only retains the leaf after the authenticated
                // connected state, and only into storage `finishInit` lent it.
                .client_identity = if (retain_client_identity)
                    s.hs.clientCertificateDer()
                else
                    null,
                .peer_fingerprint = if (role == .client)
                    s.hs.peerCertificateFingerprint()
                else
                    null,
                .client_fingerprint = if (role == .server)
                    s.hs.clientCertificateFingerprint()
                else
                    null,
            };
        }

        /// True when a read can return data without touching the transport:
        /// decrypted bytes are pending, or a complete record is already
        /// buffered. The reader task owns this query. Poll-style loops use it
        /// to drain coalesced records without a transport read.
        pub fn hasBuffered(s: *Self) bool {
            s.assertPinned();
            return s.pending.len > 0 or
                s.reader_impl.interface.bufferedLen() > 0 or
                s.rb.hasRecord();
        }

        /// Flush staged plaintext, send `close_notify`, and keep the read side
        /// open for the peer's response. Idempotent.
        ///
        /// The flush is a safety net, not a substitute for flushing. Callers
        /// inspect `writeError()` when delivery matters.
        ///
        /// The writer task owns this operation. RFC 8446 §6.1 permits each
        /// direction to close independently.
        pub fn closeWrite(s: *Self) void {
            s.assertPinned();
            if (s.writeClosed() or s.hasFlag(.aborted)) return;

            // Staged plaintext goes out before close_notify. Discarding bytes
            // the caller already handed to the Writer would be silent data
            // loss, and close_notify must be the last record we send.
            s.writer_impl.interface.flush() catch {
                s.setFlag(.tx_closed);
                return;
            };

            s.tx_mutex.lockUncancelable(s.io);
            defer s.tx_mutex.unlock(s.io);

            if (s.writeClosed() or s.hasFlag(.aborted)) return;
            if (s.hasFlag(.tx_poisoned)) {
                s.writer_impl.err = error.TxPoisoned;
                s.setFlag(.tx_closed);
                return;
            }
            s.flushRequestedKeyUpdateLocked() catch |err| {
                s.writer_impl.err = err;
                s.setFlag(.tx_closed);
                return;
            };
            if (s.hasFlag(.failed)) {
                s.writer_impl.err = error.TlsProtocolError;
                s.setFlag(.tx_closed);
                return;
            }

            s.setFlag(.tx_closed);
            const record = s.hs.sendAlert(.close_notify, &s.control_out) catch |err| {
                s.writer_impl.err = mapWriteError(err);
                return;
            };
            s.writePreparedRecord(record) catch |err| {
                s.writer_impl.err = err;
            };
        }

        /// Wake blocked read and write operations without destroying their
        /// state. This function is idempotent and safe during either half.
        /// Join both tasks before `close()` or `deinit()`; do not race abort
        /// against either teardown operation.
        pub fn abort(s: *Self) void {
            if (s.hasFlag(.closed)) return;
            s.assertPinned();
            if (s.hasFlag(.aborted)) return;
            s.setFlag(.aborted);
            // ziglint-ignore: Z026 -- the state records abort even if the
            // platform reports that the socket is already down.
            s.sock.shutdown(s.io, .both) catch {};
        }

        /// Flush, send `close_notify`, and close the underlying socket.
        /// Idempotent. Does not drain application data the peer may still be
        /// sending. The caller must join both halves before this call. This
        /// ownership check is an assertion and is absent in fast mode.
        pub fn close(s: *Self) void {
            s.assertPinned();
            if (s.hasFlag(.closed)) return;
            assert(!s.hasFlag(.rx_busy));
            assert(!s.hasFlag(.tx_busy));
            s.closeWrite();
            s.teardown();
        }

        /// Always-callable teardown after both halves join. It closes the
        /// socket and clears every wrapper-owned buffer. It is idempotent after
        /// a failed `connect` or `accept`. The join precondition is checked by
        /// assertions outside fast mode.
        pub fn deinit(s: *Self) void {
            if (s.hasFlag(.closed)) return;
            s.assertPinned();
            assert(!s.hasFlag(.rx_busy));
            assert(!s.hasFlag(.tx_busy));
            s.teardown();
        }

        /// Zeroing the buffers is this type's job, not the engine's: tls hands
        /// lent storage back untouched by design (#81), and every buffer here is
        /// declared by the Stream. The record and read buffers held decrypted
        /// application plaintext, so nobody else is going to do it.
        fn teardown(s: *Self) void {
            s.setFlag(.closed);
            s.pending = &.{};
            s.sock.close(s.io);
            s.storage.secureZero();
            s.out.secureZero();
            crypto.secureZero(u8, &s.control_out);
            s.read_storage.secureZero();
            if (retain_peer_chain) s.peer_chain_storage.secureZero();
            if (retain_client_identity) s.client_identity_storage.secureZero();
            if (retain_post_handshake_reassembly) s.post_handshake_reassembly_storage.secureZero();
            s.hs.deinit();
        }

        /// Record why a read failed, then return the only error the `Io.Reader`
        /// vtable can carry. `std.Io.net.Stream.Reader` does the same thing with
        /// its own `err` field. This does not latch: transport, cancellation,
        /// and flood failures leave the record state intact. Fatal TLS record
        /// errors use `failTlsRead`.
        fn failRead(s: *Self, cause: ReadError) error{ReadFailed} {
            s.reader_impl.err = cause;
            return error.ReadFailed;
        }

        /// RFC 8446 §6.2 — a fatal TLS record error terminates the connection:
        /// latch it, refuse later reads and writes, and send the mapped alert
        /// under the TX lease so it cannot race a writer or clobber its order.
        fn failTlsRead(s: *Self, err: HandshakeError) error{ReadFailed} {
            s.setFlag(.failed);
            s.reader_impl.err = mapReadError(err);
            s.sendReadFailureAlert(err);
            return error.ReadFailed;
        }

        /// Best-effort mapped alert for a latched read failure. Runs under
        /// `tx_mutex`; no alert is sent for a peer alert (the peer already
        /// explained itself) or after TX is poisoned/closed.
        fn sendReadFailureAlert(s: *Self, err: HandshakeError) void {
            const description = alert.alertForHandshakeError(err) orelse return;
            if (!s.tx_mutex.tryLock()) return;
            defer s.tx_mutex.unlock(s.io);
            if (s.hasFlag(.aborted) or s.hasFlag(.tx_poisoned) or
                s.hasFlag(.closed) or s.hasFlag(.tx_closed)) return;
            const record = s.hs.sendAlert(description, &s.control_out) catch return;
            // ziglint-ignore: Z026 -- the connection already failed; a failed
            // alert write cannot change the reported read error.
            s.writePreparedRecord(record) catch {};
        }

        /// Write-side counterpart of `failRead`.
        fn failWrite(s: *Self, cause: WriteError) error{WriteFailed} {
            s.writer_impl.err = cause;
            return error.WriteFailed;
        }

        /// Send an engine-produced record and settle the pending-write latch
        /// only after every wire byte reaches the transport.
        fn writePreparedRecord(s: *Self, bytes: []const u8) ControlWriteError!void {
            transportWriteAll(s.io, s.sock.socket.handle, bytes) catch |err| {
                s.setFlag(.tx_poisoned);
                if (s.hasFlag(.aborted)) return error.TlsAborted;
                return err;
            };
            s.hs.completeWrite();
        }

        /// Answer a received KeyUpdate request. RFC 8446 §4.6.3, §5.2.
        /// RX publishes before it waits for this mutex. The active lease is
        /// therefore earlier in wire order. Every later TX boundary observes
        /// the flag under this lease before application data or close_notify.
        fn flushRequestedKeyUpdate(s: *Self) ControlWriteError!void {
            s.tx_mutex.lock(s.io) catch |err| {
                if (s.hasFlag(.aborted)) return error.TlsAborted;
                return err;
            };
            defer s.tx_mutex.unlock(s.io);
            return s.flushRequestedKeyUpdateLocked();
        }

        /// Send the update_not_requested response to a peer KeyUpdate under
        /// the active TX lease. The engine's obligation is cleared by the
        /// KeyUpdate ratchet, so a raced writer can answer without waiting for
        /// RX to publish the atomic flag first.
        fn answerOwedKeyUpdateLocked(s: *Self) ControlWriteError!void {
            if (s.hasFlag(.aborted)) return error.TlsAborted;
            if (s.hasFlag(.failed)) return error.TlsProtocolError;
            if (s.hasFlag(.tx_poisoned)) return error.TxPoisoned;
            const record = s.hs.sendKeyUpdate(
                &s.control_out,
                .update_not_requested,
            ) catch |err| {
                s.setFlag(.tx_poisoned);
                return mapWriteError(err);
            };
            try s.writePreparedRecord(record);
            s.clearFlag(.tx_update_pending);
        }

        fn flushRequestedKeyUpdateLocked(s: *Self) ControlWriteError!void {
            if (s.hasFlag(.aborted)) return error.TlsAborted;
            if (s.hasFlag(.failed)) return error.TlsProtocolError;
            if (!s.hasFlag(.tx_update_pending)) return;
            if (s.hasFlag(.tx_poisoned)) return error.TxPoisoned;
            if (s.writeClosed()) {
                // RFC 8446 §4.6.3 requires the response only before the next
                // application record. close_notify was already our last TX.
                s.clearFlag(.tx_update_pending);
                return;
            }
            return s.answerOwedKeyUpdateLocked();
        }

        /// RFC 8446 §5.5 — send KeyUpdate(update_not_requested) before the next
        /// application-data record once the TX key reaches its AEAD usage
        /// limit threshold. Called under `tx_mutex`; the control record uses
        /// `control_out` so staged writer plaintext is untouched.
        fn rekeyIfDueLocked(s: *Self) ControlWriteError!void {
            if (s.hasFlag(.aborted)) return error.TlsAborted;
            if (s.hasFlag(.failed)) return error.TlsProtocolError;
            if (!s.hs.txKeyUpdateDue()) return;
            if (s.hasFlag(.tx_poisoned)) return error.TxPoisoned;
            const record = s.hs.sendKeyUpdate(
                &s.control_out,
                .update_not_requested,
            ) catch |err| {
                s.setFlag(.tx_poisoned);
                return mapWriteError(err);
            };
            try s.writePreparedRecord(record);
        }

        /// RFC 8446 §6.2 — best effort. A failed alert write cannot change the
        /// outcome, and a latched pending write means the engine cannot encode
        /// one at all.
        fn sendFatalAlert(s: *Self, description: alert.Description) void {
            if (s.hs.sendAlert(description, &s.control_out)) |record| {
                // ziglint-ignore: Z026 -- the handshake already failed; a
                // failed courtesy alert cannot change the reported error.
                s.writePreparedRecord(record) catch {};
            } else |_| {}
        }

        /// Handshake failures for this role. Transport failures do not come
        /// through here: they are already in the public set, and an alert
        /// cannot reach a peer whose socket just failed.
        const HandshakeFailure = if (role == .client) ConnectError else AcceptError;

        /// Report a handshake failure to the peer (RFC 8446 §6.2), then coarsen
        /// it for the caller.
        fn handshakeFailure(s: *Self, err: HandshakeError) HandshakeFailure {
            if (alert.alertForError(err)) |description| s.sendFatalAlert(description);
            return if (role == .client)
                mapClientHandshakeError(err)
            else
                mapServerHandshakeError(err);
        }

        /// Drive the client handshake to completion. RFC 8446 Appendix A.1.
        fn driveClientHandshake(s: *Self) ConnectError!void {
            const io = s.io;
            const handle = s.sock.socket.handle;

            const ch = s.hs.start(&s.out.data) catch |err| return s.handshakeFailure(err);
            try transportWriteAll(io, handle, ch);
            s.hs.completeWrite();

            while (!s.hs.isConnected()) {
                const n = try transportRead(io, handle, s.rb.writable());
                // The peer hung up mid-handshake. RFC 8446 §6.1 requires
                // close_notify; a bare FIN here is a truncated handshake, not a
                // clean shutdown.
                if (n == 0) return s.handshakeFailure(error.UnexpectedEof);
                s.rb.advance(n);

                while (true) {
                    // Stop once connected — remaining records (app data,
                    // session tickets) belong to the Reader.
                    if (s.hs.isConnected()) break;
                    const record = nextRecord(&s.rb) catch |err| return s.handshakeFailure(err);
                    const ev = s.hs.handleRecord(record orelse break, &s.out.data) catch |err|
                        return s.handshakeFailure(err);
                    switch (ev) {
                        .write => |bytes| {
                            try transportWriteAll(io, handle, bytes);
                            s.hs.completeWrite();
                        },
                        .none => {},
                        .application_data,
                        .closed,
                        .key_update,
                        .new_session_ticket,
                        => return s.handshakeFailure(error.UnexpectedRecord),
                    }
                }
            }
        }

        /// Drive the server handshake to completion. RFC 8446 Appendix A.2.
        fn driveServerHandshake(s: *Self) AcceptError!void {
            const io = s.io;
            const handle = s.sock.socket.handle;

            while (!s.hs.isConnected()) {
                const n = try transportRead(io, handle, s.rb.writable());
                if (n == 0) return s.handshakeFailure(error.UnexpectedEof);
                s.rb.advance(n);

                while (true) {
                    // Stop once connected — app data sent right after Finished
                    // belongs to the Reader.
                    if (s.hs.isConnected()) break;
                    const record = nextRecord(&s.rb) catch |err| return s.handshakeFailure(err);
                    const ev = s.hs.handleRecord(record orelse break, &s.out.data) catch |err| {
                        // A failed handshake cannot expose connected APIs. In
                        // particular, local client-identity retention failure
                        // must happen before the core commits its state.
                        assert(!s.hs.isConnected());
                        return s.handshakeFailure(err);
                    };
                    switch (ev) {
                        .write => |hello| {
                            try transportWriteAll(io, handle, hello);
                            s.hs.completeWrite();
                            // ServerHello went out in the clear; the rest of
                            // the flight is encrypted under handshake keys.
                            // Worst-case fragmentation storage is transient,
                            // not part of every established connection slot.
                            var flight_buffer: tls.ServerHandshake.FlightBuffer = .empty;
                            const flight = s.hs.sendServerFlightBuffered(&flight_buffer) catch |err|
                                return s.handshakeFailure(err);
                            if (flight) |bytes| {
                                try transportWriteAll(io, handle, bytes);
                                s.hs.completeWrite();
                            }
                        },
                        .none => {},
                        .application_data,
                        .closed,
                        .key_update,
                        // Tickets are server-issued (RFC 8446 §4.6.1).
                        .new_session_ticket,
                        => return s.handshakeFailure(error.UnexpectedRecord),
                    }
                }
            }
        }

        // ── Writer drain and rebase ──────────────

        /// `defaultRebase` hides the preserved tail by lowering `end` and
        /// draining the prefix, then moves the tail to the front. Here the
        /// drain encrypts `out[header_len..]` in place, and
        /// `encryptPrepared` writes the content-type byte and 16-byte tag
        /// immediately past the drained plaintext, over the first 17 bytes of
        /// that tail. Save them across the drain before rebasing.
        fn rebaseImpl(
            io_w: *Io.Writer,
            preserve: usize,
            minimum_len: usize,
        ) WriterError!void {
            if (io_w.buffer.len - io_w.end >= minimum_len) return;
            assert(preserve <= io_w.buffer.len);
            assert(io_w.buffer.len - preserve >= minimum_len);

            const trailer_len = tls.RecordLayer.overhead - frame.header_len;
            const preserved_len = @min(preserve, io_w.end);
            const preserved_head = io_w.end - preserved_len;
            const saved_len = @min(preserved_len, trailer_len);
            var saved: [trailer_len]u8 = undefined;
            defer crypto.secureZero(u8, &saved);
            @memcpy(saved[0..saved_len], io_w.buffer[preserved_head..][0..saved_len]);

            // Hide the preserved tail and send the prefix. Restore `end` only
            // when `drainImpl` fails before `consumeAll()` runs: after it runs,
            // `out` holds ciphertext and must not reappear as buffered
            // plaintext.
            const orig_end = io_w.end;
            io_w.end = preserved_head;
            errdefer if (io_w.end == preserved_head) {
                io_w.end = orig_end;
            };
            while (io_w.end != 0) {
                const consumed = try drainImpl(io_w, &.{""}, 1);
                assert(consumed == 0);
            }

            @memmove(
                io_w.buffer[saved_len..preserved_len],
                io_w.buffer[preserved_head + saved_len .. preserved_head + preserved_len],
            );
            @memcpy(io_w.buffer[0..saved_len], saved[0..saved_len]);
            io_w.end = preserved_len;
        }

        fn drainImpl(io_w: *Io.Writer, data: []const []const u8, splat: usize) WriterError!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));
            const s: *Self = @alignCast(@fieldParentPtr("writer_impl", w));
            s.assertPinned();
            s.acquireHalf(.tx_busy);
            defer s.releaseHalf(.tx_busy);

            s.tx_mutex.lock(s.io) catch |err| {
                if (s.hasFlag(.aborted)) return s.failWrite(error.TlsAborted);
                return s.failWrite(err);
            };
            defer s.tx_mutex.unlock(s.io);

            if (s.hasFlag(.aborted)) return s.failWrite(error.TlsAborted);
            if (s.hasFlag(.failed)) return s.failWrite(error.TlsProtocolError);
            if (s.hasFlag(.tx_poisoned)) return s.failWrite(error.TxPoisoned);
            if (s.writeClosed()) return s.failWrite(error.TlsClosed);

            // Buffered plaintext is staged in `out[header_len..]`; encrypt it
            // in place.
            const buffered_len = io_w.end;
            if (buffered_len > 0) try sendBufferedPlaintext(s, buffered_len);

            // Remaining data slices and splats bypass the staging buffer. The
            // return value excludes buffered bytes, which were already
            // consumed above.
            var total: usize = 0;
            if (data.len > 0) {
                for (data[0 .. data.len - 1]) |slice| {
                    try sendPlaintextChunked(s, slice);
                    total += slice.len;
                }
                const last = data[data.len - 1];
                for (0..splat) |_| {
                    try sendPlaintextChunked(s, last);
                    total += last.len;
                }
            }
            return total;
        }

        /// Encrypt the plaintext the Writer staged in `out[header_len..]` in
        /// place and send it as one record. RFC 8446 §5.2, §4.6.3.
        fn sendBufferedPlaintext(s: *Self, plaintext_len: usize) WriterError!void {
            assert(plaintext_len > 0);
            assert(plaintext_len <= s.writer_impl.interface.buffer.len);
            assert(plaintext_len <= s.hs.maxOutboundPlaintext());
            // A peer KeyUpdate response and an automatic usage-limit rekey
            // precede any application-data record and use `control_out`, so
            // they cannot touch the staged plaintext.
            s.flushRequestedKeyUpdateLocked() catch |err| return s.failWrite(err);
            s.rekeyIfDueLocked() catch |err| return s.failWrite(err);
            // Encryption overwrites the staged plaintext in place; drop it
            // from the Writer first so `buffered()` can never expose
            // ciphertext after a write or encrypt failure.
            _ = s.writer_impl.interface.consumeAll();
            var retries: u8 = 0;
            const record = while (true) {
                break s.hs.sendPreparedApplicationData(
                    plaintext_len,
                    &s.out.data,
                ) catch |err| switch (err) {
                    // W2: RX may have recorded the peer's update_requested
                    // KeyUpdate in the engine between the flag check above and
                    // this call. Answer it under the same TX lease and retry
                    // with the still-intact staged plaintext instead of
                    // poisoning TX.
                    error.PendingKeyUpdateResponse => {
                        if (retries == 16) {
                            s.setFlag(.tx_poisoned);
                            return s.failWrite(mapWriteError(err));
                        }
                        retries += 1;
                        s.answerOwedKeyUpdateLocked() catch |flush_err|
                            return s.failWrite(flush_err);
                        continue;
                    },
                    else => {
                        // Encryption may have partially overwritten `out`
                        // before failing; poison TX so close/closeWrite cannot
                        // re-encrypt it.
                        s.setFlag(.tx_poisoned);
                        return s.failWrite(mapWriteError(err));
                    },
                };
            };
            s.writePreparedRecord(record) catch |err| return s.failWrite(err);
        }

        /// Send one plaintext chunk within the negotiated RFC 8449 TX limit.
        fn sendPlaintext(s: *Self, plaintext: []const u8) WriterError!void {
            assert(plaintext.len <= s.hs.maxOutboundPlaintext());
            s.flushRequestedKeyUpdateLocked() catch |err| return s.failWrite(err);
            s.rekeyIfDueLocked() catch |err| return s.failWrite(err);
            var retries: u8 = 0;
            const record = while (true) {
                break s.hs.sendApplicationData(
                    plaintext,
                    &s.out.data,
                ) catch |err| switch (err) {
                    error.PendingKeyUpdateResponse => {
                        if (retries == 16) return s.failWrite(mapWriteError(err));
                        retries += 1;
                        s.answerOwedKeyUpdateLocked() catch |flush_err|
                            return s.failWrite(flush_err);
                        continue;
                    },
                    else => return s.failWrite(mapWriteError(err)),
                };
            };
            s.writePreparedRecord(record) catch |err| return s.failWrite(err);
        }

        /// Split plaintext across records when it exceeds one record payload.
        fn sendPlaintextChunked(s: *Self, plaintext: []const u8) WriterError!void {
            var rest = plaintext;
            while (rest.len > 0) {
                const chunk_len = @min(rest.len, s.hs.maxOutboundPlaintext());
                try sendPlaintext(s, rest[0..chunk_len]);
                rest = rest[chunk_len..];
            }
        }

        // ── Init helpers ──────────────

        fn serverConfig(
            options: Options,
            io: Io,
        ) tls.ServerHandshake.CredentialError!tls.ServerHandshake.ServerConfig {
            var server_policy: tls.ServerHandshake.ServerConfig = .{
                .alpn_protocols = options.alpn,
                .hybrid_groups = options.hybrid_groups,
                .credentials = .{ .single = try .init(.init(options.cert_chain), options.signer) },
                .record_size_limit = options.record_size_limit,
            };
            switch (options.client_auth) {
                .none => {},
                inline .optional, .required => |trust, mode| {
                    server_policy.client_auth = if (mode == .optional) .optional else .required;
                    server_policy.client_auth_now_sec = Io.Timestamp.now(io, .real).toSeconds();
                    switch (trust) {
                        .bundle => |bundle| server_policy.client_auth_bundle = bundle,
                        .insecure => server_policy.insecure_no_client_chain_anchor = true,
                        .leaf_fingerprint => {
                            server_policy.client_certificate_identity = .leaf_fingerprint;
                        },
                    }
                },
            }
            return server_policy;
        }

        fn init(io: Io, sock: net.Stream, hs: Engine) Self {
            return .{
                .sock = sock,
                .io = io,
                .hs = hs,
                .storage = .empty,
                .rb = undefined, // patched in finishInit
                .out = .empty,
                .control_out = undefined,
                .reader_impl = undefined, // patched in finishInit
                .writer_impl = undefined, // patched in finishInit
            };
        }

        /// Wire up everything that points into `s`. After this the value must
        /// not be moved or copied.
        fn finishInit(s: *Self) void {
            s.pinned = s;
            s.rb = .init(&s.storage.data);
            switch (role) {
                // The client's reassembly buffer belongs to the worker
                // scratch; `connect` lends it before finishInit runs.
                .client => s.hs.bindStorage(.{
                    .peer_certificate = if (retain_peer_chain)
                        &s.peer_chain_storage.data
                    else
                        null,
                }),
                // The server's reassembly buffer belongs to the worker
                // scratch; `accept` lends it before finishInit runs.
                .server => {},
            }
            if (retain_client_identity)
                s.hs.useClientCertificateBuffer(&s.client_identity_storage.data);
            s.reader_impl = .init(s);
            s.writer_impl = .init(s);
        }

        /// Point the Writer at the plaintext region of `out` once the
        /// handshake has fixed the outbound RFC 8449 limit (fixed for every
        /// later traffic epoch by §4). A full buffer plus the content-type
        /// byte and AEAD tag always fits in `out`.
        fn configureWriterBuffer(s: *Self) void {
            const capacity = @min(config.write_buffer, s.hs.maxOutboundPlaintext());
            assert(capacity > 0);
            assert(capacity <= frame.max_plaintext_len);
            s.writer_impl.interface.buffer =
                s.out.data[frame.header_len .. frame.header_len + capacity];
        }

        /// The pre-init failure path (`connect`/`accept` keygen, #88): `s.*`
        /// is still the caller's `undefined`, so the flag word — the one
        /// field `deinit` reads — is initialized by hand to keep the
        /// documented failure contract (a later `deinit` is a no-op), and
        /// the owned socket is closed before the error is returned.
        /// Never use on an initialized stream; use `deinit` instead.
        pub fn abortBeforeInit(s: *Self, io: Io, sock: net.Stream) void {
            sock.close(io);
            s.state = .init(flagMask(.closed));
        }

        /// Client only. Wrap a CONNECTED `std.Io.net.Stream` and run the TLS
        /// 1.3 handshake to completion. Moves the socket into `s`. Eager: all
        /// handshake errors (cert verification, ALPN no-overlap, alerts)
        /// surface here rather than leaking into the first read. `scratch`
        /// belongs to the worker and can serve connection after connection;
        /// on success the connection carries only the compact
        /// `EstablishedClientSession` (#271).
        ///
        /// On failure the peer gets a fatal alert where one is warranted, the
        /// socket is closed, and buffers are zeroed — a later `deinit` is
        /// harmless but unnecessary. A local keygen failure (#88) predates
        /// in-place init; `abortBeforeInit` keeps the same contract there,
        /// and no secret has reached the buffers on that path.
        pub fn connect(
            s: *Self,
            io: Io,
            sock: net.Stream,
            options: Options,
            scratch: *Scratch,
        ) ConnectError!void {
            switch (role) {
                .client => {
                    options.validate() catch {
                        s.abortBeforeInit(io, sock);
                        return error.InvalidOptions;
                    };

                    var client_keypair: tls.x25519.KeyPair =
                        tls.x25519.KeyPair.generate() catch |err| {
                            s.abortBeforeInit(io, sock);
                            return switch (err) {
                                error.LibcryptoFailed, error.IdentityElement => error.InternalError,
                            };
                        };
                    defer client_keypair.secureZero();
                    var random: tls.Random = .empty;
                    io.random(&random.data);
                    defer random.secureZero();

                    // Ours, not the peer's (#88): no alert, no protocol
                    // classification.
                    var keypairs: tls.ClientHandshake.KeyPairs =
                        tls.ClientHandshake.KeyPairs.init(client_keypair) catch |err| {
                            s.abortBeforeInit(io, sock);
                            return switch (err) {
                                error.LibcryptoFailed, error.IdentityElement => error.InternalError,
                            };
                        };
                    defer keypairs.secureZero();
                    if (options.requiresP384()) {
                        var p384_keypair = tls.p384.KeyPair.generate() catch |err| {
                            s.abortBeforeInit(io, sock);
                            return switch (err) {
                                error.LibcryptoFailed, error.IdentityElement => error.InternalError,
                            };
                        };
                        defer p384_keypair.secureZero();
                        keypairs.useP384(p384_keypair);
                    }

                    const client_credentials: ?tls.ClientHandshake.ClientCredentials =
                        if (options.client_credentials) |creds|
                            coreClientCredentials(creds) catch {
                                s.abortBeforeInit(io, sock);
                                return error.InvalidOptions;
                            }
                        else
                            null;
                    scratch.hs = .init(.{
                        .keypairs = keypairs,
                        .host_name = options.host,
                        .now_sec = Io.Timestamp.now(io, .real).toSeconds(),
                        .random = random,
                        .alpn_protocols = options.alpn,
                        .hybrid = options.hybrid,
                        .advertised_groups = options.advertised_groups,
                        .key_share_groups = options.key_share_groups,
                        .record_size_limit = options.record_size_limit,
                        .credentials = client_credentials,
                    });
                    // The scratch owns the engine and the reassembly buffer
                    // for this connection: the Stream points at them and never
                    // deinits them, so these defers cover every path below,
                    // successful or not. After extraction the engine is an
                    // empty husk whose deinit only wipes the duplicate secret
                    // bytes it still holds.
                    defer scratch.reassembly.secureZero();
                    defer scratch.leaf_key.secureZero();
                    defer scratch.hs.deinit();
                    scratch.hs.bindStorage(.{
                        .reassembly = &scratch.reassembly.data,
                        .leaf_key_storage = &scratch.leaf_key.data,
                    });

                    // In-place init before the next fallible step, so no
                    // error path past this point leaves `s` undefined.
                    s.* = .init(io, sock, .{ .handshaking = &scratch.hs });
                    s.finishInit();
                    errdefer s.deinit();

                    // Defers unwind in reverse: policy pointer cleared first,
                    // then the bundle memory it referenced.
                    var bundle: crypto.Certificate.Bundle = .empty;
                    var bundle_gpa: ?mem.Allocator = null;
                    defer if (bundle_gpa) |gpa| bundle.deinit(gpa);
                    // TLS 1.3 only needs trust anchors during the handshake.
                    defer scratch.hs.core.policy.bundle = null;

                    switch (options.verify) {
                        .system_bundle => |gpa| {
                            const now = Io.Timestamp.now(io, .real);
                            trust_store.loadSystem(&bundle, gpa, io, now) catch |err| {
                                return switch (err) {
                                    error.OutOfMemory => error.OutOfMemory,
                                    else => error.CertificateVerificationFailed,
                                };
                            };
                            bundle_gpa = gpa;
                            scratch.hs.core.policy.bundle = &bundle;
                        },
                        .bundle => |b| scratch.hs.core.policy.bundle = b,
                        .insecure => scratch.hs.core.policy.insecure_no_chain_anchor = true,
                        .leaf_fingerprint => scratch.hs.core.policy.identity = .leaf_fingerprint,
                    }

                    try s.driveClientHandshake();

                    // The client Finished authenticated the server. From here
                    // the connection carries the compact session, not the
                    // handshake engine or its reassembly buffer (#271).
                    s.hs.extractEstablished();
                    if (retain_post_handshake_reassembly) {
                        s.hs.bindPostHandshakeStorage(&s.post_handshake_reassembly_storage.data);
                    } else {
                        s.hs.bindPostHandshakeStorage(&.{});
                    }
                    s.configureWriterBuffer();
                },
                .server => @compileError("connect is client-only; use accept on tls_std.Server"),
            }
        }

        /// Server only. Wrap an ACCEPTED `std.Io.net.Stream` and run the
        /// server-side handshake to completion. Moves the socket into `s`.
        /// No allocator: the server presents a chain, it does not anchor one.
        ///
        /// Same failure contract as `connect`, including the keygen path
        /// (#88).
        pub fn accept(
            s: *Self,
            io: Io,
            sock: net.Stream,
            options: Options,
            scratch: *Scratch,
        ) AcceptError!void {
            switch (role) {
                .server => {
                    options.validate() catch |err| {
                        s.abortBeforeInit(io, sock);
                        return switch (err) {
                            error.MissingCredentials => error.MissingCredentials,
                            else => error.InvalidOptions,
                        };
                    };

                    var server_keypair: tls.x25519.KeyPair =
                        tls.x25519.KeyPair.generate() catch |err| {
                            s.abortBeforeInit(io, sock);
                            return switch (err) {
                                error.LibcryptoFailed, error.IdentityElement => error.InternalError,
                            };
                        };
                    defer server_keypair.secureZero();
                    var random: tls.Random = .empty;
                    io.random(&random.data);
                    defer random.secureZero();

                    // Ours, not the peer's (#88) — see `connect`.
                    var keypairs: tls.ServerHandshake.KeyPairs =
                        tls.ServerHandshake.KeyPairs.init(server_keypair) catch |err| {
                            s.abortBeforeInit(io, sock);
                            return switch (err) {
                                error.LibcryptoFailed, error.IdentityElement => error.InternalError,
                            };
                        };
                    defer keypairs.secureZero();
                    if (tls.capabilities.requiresP384(options.hybrid_groups)) {
                        keypairs.p384 = tls.p384.KeyPair.generate() catch |err| {
                            s.abortBeforeInit(io, sock);
                            return switch (err) {
                                error.LibcryptoFailed, error.IdentityElement => error.InternalError,
                            };
                        };
                    }

                    const server_config = serverConfig(options, io) catch {
                        s.abortBeforeInit(io, sock);
                        return error.MissingCredentials;
                    };
                    scratch.hs = .init(
                        server_config,
                        .{
                            .keypairs = keypairs,
                            .random = random,
                        },
                    );
                    // The scratch owns the engine and the reassembly buffer
                    // for this connection: the Stream points at them and never
                    // deinits them, so this one defer covers every path below,
                    // successful or not. After extraction the engine is an
                    // empty husk whose deinit only wipes the duplicate secret
                    // bytes it still holds.
                    defer scratch.reassembly.secureZero();
                    defer scratch.leaf_key.secureZero();
                    defer scratch.hs.deinit();

                    scratch.hs.bindStorage(.{
                        .reassembly = &scratch.reassembly.data,
                        .leaf_key_storage = &scratch.leaf_key.data,
                    });
                    s.* = .init(io, sock, .{ .handshaking = &scratch.hs });
                    s.finishInit();
                    errdefer s.deinit();
                    scratch.hs.server_credentials.validate() catch
                        return error.InvalidOptions;

                    try s.driveServerHandshake();

                    // The handshake is complete and every ticket it owed has
                    // been flushed (extractEstablished asserts that). From here
                    // the connection carries the session, not the engine, so
                    // its slot no longer pays for a handshake (#169).
                    s.hs.extractEstablished();
                    s.configureWriterBuffer();
                },
                .client => @compileError("accept is server-only; use connect on tls_std.Client"),
            }
        }
    };
}

// ───────────────────────────────
// Client / Server
// ───────────────────────────────

/// A TLS 1.3 client connection with custom buffer sizing.
pub fn ClientWith(comptime config: Config) type {
    return StreamImpl(tls.ClientHandshake, .client, config);
}

/// A TLS 1.3 server connection with custom buffer sizing.
pub fn ServerWith(comptime config: Config) type {
    return StreamImpl(ServerEngine, .server, config);
}

/// A TLS 1.3 client connection with default buffers (~67 KB). Self-referential
/// and large: declare it `undefined`, initialize in place with `connect`, and
/// never move or copy the value afterward (the `std.Thread.Pool` pattern). A
/// moved Stream trips an assert in debug and safe builds rather than corrupting
/// silently. Use `ClientWith` to resize the buffers.
pub const Client = ClientWith(.{});

/// A TLS 1.3 server connection with default buffers (~67 KB). Same placement
/// rules as `Client`.
pub const Server = ServerWith(.{});

// ───────────────────────────────
// Tests
// ───────────────────────────────
//
// Round-trip tests that need certificate fixtures live in `src/tests.zig` so
// the library module itself has no test-fixture dependency.

test "public error mapping: a cert failure never degrades to a protocol error" {
    try testing.expectEqual(
        ConnectError.CertificateExpired,
        mapClientHandshakeError(error.CertificateExpired),
    );
    try testing.expectEqual(
        ConnectError.TlsAlertReceived,
        mapClientHandshakeError(error.PeerAlert),
    );
    try testing.expectEqual(
        ConnectError.RecordOverflow,
        mapClientHandshakeError(error.RecordTooLarge),
    );
    // A server picking an unoffered suite is illegal_parameter for a client,
    // not a negotiation result.
    try testing.expectEqual(
        ConnectError.HandshakeProtocolError,
        mapClientHandshakeError(error.UnsupportedCipherSuite),
    );
    // The same core error is a real negotiation outcome for a server.
    try testing.expectEqual(
        AcceptError.UnsupportedCipherSuite,
        mapServerHandshakeError(error.UnsupportedCipherSuite),
    );
    try testing.expectEqual(
        AcceptError.MissingCredentials,
        mapServerHandshakeError(error.MissingServerCredentials),
    );
}

// #173 — a refusal a caller can act on gets its own name: renew the
// certificate, dial the right host, install the anchor. Everything else stays
// in the bucket, because there is nothing different to do about it.
test "public error mapping: certificate causes survive the projection" {
    try testing.expectEqual(
        ConnectError.CertificateNotYetValid,
        mapClientHandshakeError(error.CertificateNotYetValid),
    );
    try testing.expectEqual(
        ConnectError.CertificateHostMismatch,
        mapClientHandshakeError(error.CertificateHostMismatch),
    );
    try testing.expectEqual(
        ConnectError.CertificateIssuerNotFound,
        mapClientHandshakeError(error.CertificateIssuerNotFound),
    );
    // A bundle with no matching anchor is the same failure by another name.
    try testing.expectEqual(
        ConnectError.CertificateIssuerNotFound,
        mapClientHandshakeError(error.MissingTrustAnchor),
    );
    try testing.expectEqual(
        ConnectError.CertificateSignatureInvalid,
        mapClientHandshakeError(error.CertificateSignatureInvalid),
    );
    // No distinct action, so no distinct name.
    try testing.expectEqual(
        ConnectError.CertificateVerificationFailed,
        mapClientHandshakeError(error.CertificateChainTooLong),
    );
    try testing.expectEqual(
        ConnectError.CertificateVerificationFailed,
        mapClientHandshakeError(error.CertificateUnsupportedCriticalExtension),
    );

    // The server keeps the same split, minus the hostname cause.
    try testing.expectEqual(
        AcceptError.CertificateExpired,
        mapServerHandshakeError(error.CertificateExpired),
    );
    try testing.expectEqual(
        AcceptError.CertificateIssuerNotFound,
        mapServerHandshakeError(error.CertificateIssuerNotFound),
    );
    try testing.expectEqual(
        AcceptError.CertificateVerificationFailed,
        mapServerHandshakeError(error.CertificateChainTooLong),
    );
}

// RFC 8446 §4.3.2, §5.2 — client-credential faults are caller configuration:
// a signer scheme the server never offered, or a chain that cannot fit one
// record's plaintext. Reported as InvalidOptions, not blamed on the peer or
// on wrapper buffer sizing.
test "public error mapping: client-credential faults are InvalidOptions" {
    try testing.expectEqual(
        ConnectError.InvalidOptions,
        mapClientHandshakeError(error.SignatureSchemeNotOffered),
    );
    // The credential-flight BufferTooShort: a chain too large for one record.
    try testing.expectEqual(
        ConnectError.InvalidOptions,
        mapClientHandshakeError(error.BufferTooShort),
    );
    // Reassembly shortfalls stay a sizing fault (HandshakeBufferTooShort).
    try testing.expectEqual(
        ConnectError.HandshakeBufferTooShort,
        mapClientHandshakeError(error.HandshakeBufferTooShort),
    );
}

// RFC 8446 §4.4.2 — a verified client leaf that cannot fit the caller's
// retention storage is a sizing fault, not a rejected certificate.
test "public error mapping: undersized client-identity storage is HandshakeBufferTooShort" {
    try testing.expectEqual(
        AcceptError.HandshakeBufferTooShort,
        mapServerHandshakeError(error.ClientCertificateTooLarge),
    );
    // ... while a missing required certificate stays a rejection.
    try testing.expectEqual(
        AcceptError.ClientCertificateRejected,
        mapServerHandshakeError(error.ClientCertificateRequired),
    );
}

// RFC 8446 §6.2 — the peer receives the specific alert TLS defines for the
// failure that occurred, not the coarse class bucket; and a peer that already
// aborted gets silence.
test "alert fidelity: specific descriptions, silence after a peer alert" {
    try testing.expectEqual(
        alert.Description.decrypt_error,
        alert.alertForError(error.SignatureVerificationFailed).?,
    );
    try testing.expectEqual(
        alert.Description.bad_record_mac,
        alert.alertForError(error.AuthenticationFailed).?,
    );
    try testing.expectEqual(
        alert.Description.unknown_ca,
        alert.alertForError(error.MissingTrustAnchor).?,
    );
    try testing.expectEqual(
        alert.Description.certificate_expired,
        alert.alertForError(error.CertificateExpired).?,
    );
    // The peer already sent a fatal alert; §6.2 says close without replying.
    try testing.expectEqual(@as(?alert.Description, null), alert.alertForError(error.PeerAlert));
}

test "Config: buffer sizing is the whole story of the Stream footprint" {
    // Zig 0.16, aarch64-linux/OpenSSL: Client 152_032, Server 135_184. Both
    // gained 96 bytes when the handshake suite started retaining the two
    // handshake traffic secrets for the step core; the ceilings move with that
    // deliberately.
    // The stream includes bounded HRR identity metadata (#103) and declined
    // early-data state (#111). These ceilings are coarse backstops; the
    // exact-delta assertions below guard caller-configured buffer growth.
    // Zig 0.17 aarch64 native measured Client 152_176 and Server 83_840.
    // #245 raised the retained leaf-key capacity from 1,024 to 2,592 bytes,
    // which adds 1,568 to both handshake structs and nothing to the compact
    // session: Client is 153_744 and Server.Scratch grows by the same 1_568.
    // #258 measures native Client at 153_712 with one standalone KEM slot.
    // Crypto now keeps both native ML-KEM key pairs and both standalone groups
    // are advertised. #275 replaced RecordLayer with directional layers and
    // EstablishedSession's Suite with AppSecrets, and crypto a6b830f shrank
    // native KemKey to 65 B and AeadContext to 464 B on aarch64 (576 B aligned
    // to 64 on x86_64). On aarch64-linux the
    // largest layouts now measure OpenSSL Client 153_416 / Server 83_128 /
    // Scratch 37_536, AWS-LC 155_144 / 84_280 / 39_264, BoringSSL 155_112 /
    // 84_264 / 39_232, and native 154_976 / 84_080 / 38_992. The ceilings keep
    // 64 bytes of headroom over the larger x86_64 layout.
    // #271 moved the client handshake engine and reassembly buffer out of the
    // connection into `Client.Scratch` and extracts
    // `EstablishedClientSession` at `connect`: aarch64 OpenSSL Client
    // 83_160 / Scratch 70_256, native 84_112 / 71_808.
    // #269 removed the inline 2,594-byte LeafPublicKey from both phase unions
    // and phase-scoped the client KEM keys: ServerHandshake 4,760 -> 2,416
    // OpenSSL (AWS-LC 4,144, BoringSSL 4,112, native 3,872); ClientHandshake
    // 4,720 -> 2,104 OpenSSL (AWS-LC 3,832, BoringSSL 3,800, native 3,696).
    // The worker scratch gains the 2,592-byte leaf key storage, so Server.Scratch
    // grows 248 B while the connection-side engine shrinks 2,344 B. #274
    // shrinks both handshake engines another 336 B: ServerHandshake 2,080
    // OpenSSL (AWS-LC 3,808, BoringSSL 3,776, native 3,536), ClientHandshake
    // 1,768 OpenSSL (AWS-LC 3,496, BoringSSL 3,464, native 3,360).
    // #273 removed the duplicate 16 KiB TX staging buffer: `Writer.buffer`
    // now slices `out[header_len..]` capped to the negotiated RFC 8449 TX
    // limit, and `sendPreparedApplicationData` encrypts it in place. A 27-byte
    // `control_out` carries post-handshake control records (KeyUpdate,
    // close_notify, alerts) so the reader cannot touch staged TX plaintext.
    // On aarch64-linux Client/Server measure OpenSSL 66_800 / 66_768,
    // AWS-LC 67_952 / 67_920, BoringSSL 67_936 / 67_904, and native
    // 67_808 / 67_776 (with crypto's 496 B in-place unroll8 AeadContext).
    // Native x86_64 measures 68_160 / 68_096 because crypto's x86_64 AES-GCM
    // key cache is 576 B aligned to 64. #280 adds an optional 32-byte leaf
    // fingerprint to each connected engine, so the ceilings move by 64 B.
    // #281 retains the exporter secret: OpenSSL Client/Server measure
    // 66_912 / 66_848 and native 67_920 / 67_856 on aarch64. Review arithmetic
    // derives native x86_64 Client 68_224 plus Scratch 72_064 and Server
    // 68_224 plus Scratch 39_488. Footprint confirmation is pending.
    const client_ceiling: usize = switch (tls.capabilities.active_backend) {
        .native => if (builtin.cpu.arch == .x86_64) 68_304 else 67_952,
        else => 68_176,
    };
    const server_ceiling: usize = switch (tls.capabilities.active_backend) {
        .native => if (builtin.cpu.arch == .x86_64) 68_256 else 67_888,
        else => 68_112,
    };

    // #169 — a finished server connection carries the compact session, not the
    // handshake engine or its handshake reassembly buffer. Both live in the
    // worker's `Scratch` now, so the slot pays for the session instead of the
    // engine and its reassembly (#275 shrank the engine to 4,760 bytes on
    // OpenSSL and 6,208 native; #269 shrank it to 2,416 and 3,872).
    // Slot plus scratch must not exceed what one slot used to cost, or the
    // buffer did not move out so much as get duplicated. #236's bounded SNI
    // ownership adds 128 bytes; native measured 136,384 before #245's 1,568.
    // With #275 and crypto a6b830f, Server plus Scratch measured 123_544 on
    // aarch64 (AWS-LC). #269 adds the 2,592-byte leaf key storage to the
    // scratch while shrinking ServerHandshake by 2,344 B, measuring 123_792 on
    // aarch64 AWS-LC; #274 shrinks the engine 336 B and #273 drops the
    // connection 16,360 B. The resulting 107_640 predates #281. Review
    // arithmetic puts x86_64 Server and Scratch at 107_712.
    // One scratch per worker, and it is the engine plus the handshake
    // reassembly buffer and the 2,592-byte leaf key storage. #269 measures
    // 39,512 on aarch64 AWS-LC; #274 shrinks the engine by 336 B, so the
    // scratch drops with it (native aarch64 38_912, x86_64 39_424) and 39_600
    // keeps headroom for x86_64.
    const server_handshake_ceiling: usize = switch (tls.capabilities.active_backend) {
        .openssl, .@"openssl-approved" => 2144,
        .@"aws-lc", .@"aws-lc-approved" => 3872,
        .boringssl => 3840,
        .native => if (builtin.cpu.arch == .x86_64) 4096 else 3696,
    };

    // #271 — the client connection carries the compact session, not the
    // handshake engine or its reassembly buffer; both live in `Client.Scratch`.
    // Native measures ClientEngine(false) at 1,264 B on aarch64 / 1,600 B on
    // x86_64 and ClientHandshake at 3,456 B / 3,840 B, with aarch64 carrying
    // crypto's 496-byte in-place unroll8 AeadContext and x86_64 carrying its
    // 576-byte, 64-byte-aligned AES-GCM key cache.
    const client_handshake_ceiling: usize = switch (tls.capabilities.active_backend) {
        .openssl, .@"openssl-approved" => 1848,
        .@"aws-lc", .@"aws-lc-approved" => 3576,
        .boringssl => 3544,
        .native => if (builtin.cpu.arch == .x86_64) 3912 else 3520,
    };
    // Client plus its worker scratch must not exceed what one client slot used
    // to cost; #273 shrinks the finished connection by 16,360 bytes and the
    // ceiling leaves headroom for the larger AWS-LC/BoringSSL and x86_64
    // layouts.

    // Retaining the peer chain for `info()` costs the handshake-sized buffer
    // plus the retained slice table inside the engine.
    const peer_chain_overhead =
        @sizeOf(ClientEngine(true)) - @sizeOf(ClientEngine(false));
    const Introspecting = ClientWith(.{
        .peer_chain_storage = tls.ClientHandshake.recommended_handshake_storage,
    });
    const BiggerRead = ClientWith(.{ .read_buffer = 2 * frame.max_plaintext_len });
    const Identifying = ServerWith(.{ .client_identity_storage = 2048 });
    const IdentifyingClient = ClientWith(.{ .client_identity_storage = 2048 });
    const Lean = ClientWith(.{
        .record_storage = RecordBuffer.min_storage,
        .reassembly_storage = 2 * frame.max_plaintext_len,
    });
    const Reassembling = ClientWith(.{ .post_handshake_reassembly_storage = 256 });

    comptime {
        assert(@sizeOf(Client) <= client_ceiling);
        assert(@sizeOf(Server) <= server_ceiling);
        assert(@sizeOf(Server) + @sizeOf(Server.Scratch) <= 107_712);
        assert(@sizeOf(tls.ServerHandshake) <= server_handshake_ceiling);
        assert(@sizeOf(Server.Scratch) >= @sizeOf(tls.ServerHandshake));
        assert(@sizeOf(Server.Scratch) <= 39_600);
        // #270 shrank the engine below the old 8x-over-ServerEngine ratio; the
        // compact switch target still stays smaller than the handshake engine it
        // replaces.
        assert(@sizeOf(ServerEngine) < @sizeOf(tls.ServerHandshake));
        assert(@sizeOf(tls.ClientHandshake) <= client_handshake_ceiling);
        assert(@sizeOf(ClientEngine(false)) < @sizeOf(tls.ClientHandshake));
        assert(@sizeOf(Client.Scratch) >= @sizeOf(tls.ClientHandshake));
        assert(@sizeOf(Client.Scratch) <= 72 * 1024);
        assert(@sizeOf(Client) + @sizeOf(Client.Scratch) <= 140_288);
        assert(@sizeOf(Introspecting) - @sizeOf(Client) ==
            @as(usize, tls.ClientHandshake.recommended_handshake_storage) + peer_chain_overhead);
        // Every other knob is just as literal.
        assert(@sizeOf(BiggerRead) - @sizeOf(Client) == @as(usize, frame.max_plaintext_len));
        // Server-side client-identity retention costs exactly its storage, and
        // nothing on the client.
        assert(@sizeOf(Identifying) - @sizeOf(Server) == @as(usize, 2048));
        assert(@sizeOf(Client) == @sizeOf(IdentifyingClient));
        // So a caller opening thousands of connections can trade look-ahead for
        // connection footprint, and reassembly headroom for worker scratch.
        assert(@sizeOf(Lean) < @sizeOf(Client) - 16_000);
        assert(@sizeOf(Lean.Scratch) < @sizeOf(Client.Scratch) - 32_000);
        assert(@sizeOf(Reassembling) - @sizeOf(Client) == 256);
        // write_buffer sizes the Writer's slice of `out`; it adds no storage of
        // its own to either stream.
        assert(@sizeOf(Client) == @sizeOf(ClientWith(.{ .write_buffer = 4096 })));
        assert(@sizeOf(Server) == @sizeOf(ServerWith(.{ .write_buffer = 4096 })));
    }
}
