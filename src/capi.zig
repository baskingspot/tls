//! C ABI shims for the client lifecycle (#30).
//!
//! This module exports a C-callable surface for the client-side handshake.
//! The internal layout of the client handle is opaque: the C consumer
//! allocates `baskingspot_tls_client_size()` bytes with alignment `baskingspot_tls_client_align()`
//! and passes the pointer to `baskingspot_tls_client_init_insecure`. Layout is unstable; the
//! consumer must not access the memory directly.
//!
//! The opaque-sized approach is used because `ClientHandshake.Suite` is a
//! `union(enum)` that cannot be C-represented honestly, and the security
//! review (docs/slop/security/C_ABI_SECURITY_REVIEW.md) found that
//! transparent structs leak secrets and backend pointers across C struct
//! copies. Opaque-sized handles avoid that class of bug.
//!
//! Scope: client lifecycle only. Server-side shims, RecordBuffer C ABI,
//! certificate verification, KeyUpdate initiation, PSK/resumption, and
//! dynamic linking are deferred per #30.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const build_options = @import("build_options");

const fixtures = @import("fixtures");

const alert = @import("alert.zig");
const client_hello_mod = @import("client_hello.zig");
const ClientHandshake = @import("ClientHandshake.zig");
const Config = ClientHandshake.Config;
const frame = @import("frame.zig");
const fuzz_compat = @import("fuzz_compat.zig");
const Random = @import("random.zig").Random;
const ServerHandshake = @import("ServerHandshake.zig");
const signature = @import("signature.zig");
const x25519 = @import("x25519.zig");

const CApi = @This();

// C-facing types
pub const BaskingspotTlsResult = enum(c_int) {
    ok = 0,
    err_null_parameter = 1,
    err_buffer_too_short = 2,
    err_pending_write = 3,
    err_not_connected = 4,
    err_handshake_failure = 5,
    err_peer_alert = 6,
    err_identity_element = 7,
    err_invalid_state = 8,
    err_internal = 9,
    err_unknown_alert = 10,
};

pub const BaskingspotTlsEventType = enum(c_int) {
    none = 0,
    application_data = 1,
    write = 2,
    closed = 3,
};

/// RFC 8446 §6 — the alert descriptions this engine can name, with their wire
/// values. `none` is the C ABI's own "send nothing" value, not a description.
/// A test keeps this list identical to `alert.Description`.
pub const BaskingspotTlsAlert = enum(c_int) {
    none = -1,
    close_notify = 0,
    unexpected_message = 10,
    bad_record_mac = 20,
    record_overflow = 22,
    handshake_failure = 40,
    bad_certificate = 42,
    unsupported_certificate = 43,
    certificate_revoked = 44,
    certificate_expired = 45,
    certificate_unknown = 46,
    illegal_parameter = 47,
    unknown_ca = 48,
    access_denied = 49,
    decode_error = 50,
    decrypt_error = 51,
    protocol_version = 70,
    insufficient_security = 71,
    internal_error = 80,
    inappropriate_fallback = 86,
    user_canceled = 90,
    missing_extension = 109,
    unsupported_extension = 110,
    unrecognized_name = 112,
    bad_certificate_status_response = 113,
    unknown_psk_identity = 115,
    certificate_required = 116,
    no_application_protocol = 120,
};

pub const BaskingspotTlsEvent = extern struct {
    type: BaskingspotTlsEventType,
    data: ?[*]const u8,
    data_len: usize,
    /// Set when the call failed: the alert to send before closing
    /// (RFC 8446 §6.2), or `none` when the peer's own alert forbids a reply.
    reply_alert: BaskingspotTlsAlert,
};

// Version — the package version from build.zig.zon, not a hand-maintained
// literal, so the runtime check C consumers pin against cannot drift.
fn versionImpl() callconv(.c) [*:0]const u8 {
    return build_options.version;
}

// Size / alignment
fn clientSizeImpl() callconv(.c) usize {
    return @sizeOf(CapiClient);
}

fn clientAlignImpl() callconv(.c) usize {
    return @alignOf(CapiClient);
}

// Helpers
/// The opaque C handle. The TLS client is followed by storage the C ABI owns
/// on the caller's behalf, so the Zig-facing ClientHandshake does not grow
/// for C-only needs (the host_name copy, #159). baskingspot_tls_client_size() reports
/// this wrapper's size; the layout stays opaque to C.
const CapiClient = struct {
    handshake: ClientHandshake,
    host_name_buf: [client_hello_mod.max_server_name_len]u8,
    /// Retained leaf public key between Certificate and CertificateVerify.
    leaf_key: [ClientHandshake.leaf_key_storage_len]u8,
};

/// Cast the opaque C pointer to the wrapper. The caller is responsible for
/// having allocated enough storage with correct alignment.
fn asCapiClient(ptr: ?*anyopaque) ?*CapiClient {
    const p = ptr orelse return null;
    return @as(*CapiClient, @ptrCast(@alignCast(p)));
}

/// Cast the opaque C pointer to a typed client pointer.
fn asClient(ptr: ?*anyopaque) ?*ClientHandshake {
    const c = asCapiClient(ptr) orelse return null;
    return &c.handshake;
}

/// Map a Zig error to the closest C result enum value. Unmapped errors fall
/// back to BASKINGSPOT_TLS_ERR_HANDSHAKE_FAILURE for protocol errors, or a more specific
/// code where the semantic is clear.
fn mapError(err: anyerror) BaskingspotTlsResult {
    return switch (err) {
        error.PendingWrite => .err_pending_write,
        error.BufferTooShort => .err_buffer_too_short,
        error.PeerAlert => .err_peer_alert,
        error.IdentityElement => .err_identity_element,

        // Crypto / AEAD failures.
        error.AuthenticationFailed,
        error.AeadSetupFailed,
        error.AeadEncryptFailed,
        error.MessageTooLong,
        => .err_handshake_failure,

        // Parse / framing errors.
        error.UnexpectedEof,
        error.IncompleteRecord,
        error.UnexpectedRecord,
        error.UnexpectedMessage,
        error.IllegalParameter,
        error.UnsupportedCipherSuite,
        error.UnsupportedKeyShareGroup,
        error.HandshakeBufferTooShort,
        error.CertificateKeyTooLarge,
        error.TooManyKeyUpdates,
        => .err_handshake_failure,

        // Certificate / verification.
        error.SignatureVerificationFailed,
        error.SignatureSchemeNotOffered,
        => .err_handshake_failure,

        // Server name.
        error.ServerNameTooLong => .err_handshake_failure,

        // ALPN.
        error.TooManyAlpnBytes,
        error.EmptyAlpnProtocol,
        error.AlpnProtocolTooLong,
        => .err_handshake_failure,

        // Backend / libcrypto.
        error.LibcryptoFailed => .err_handshake_failure,

        // Catch-all: anything unmapped is a handshake failure.
        else => .err_handshake_failure,
    };
}

/// RFC 8446 §6.2 — the alert a C caller should send for a failed call. The
/// engine's own mapping, not a re-derivation from the coarse result enum: a
/// wrong ServerHello cipher suite must answer `illegal_parameter`, which the
/// result code alone cannot say.
fn replyAlertFor(err: anyerror) BaskingspotTlsAlert {
    const description = alert.alertForError(err) orelse return .none;
    return @fromBackingInt(@intCast(@backingInt(description)));
}

// Client lifecycle
// Public only so the name-convention test below can see it: Zig 0.17 hides
// private declarations from @hasDecl.
pub fn clientInitInsecureImpl(
    client: ?*anyopaque,
    x25519_pub: ?[*]const u8,
    x25519_sec: ?[*]const u8,
    host_name: ?[*:0]const u8,
    random: ?[*]const u8,
    now_sec: i64,
) callconv(.c) BaskingspotTlsResult {
    if (client == null) return .err_null_parameter;
    if (x25519_pub == null or x25519_sec == null or random == null) return .err_null_parameter;

    const c = asCapiClient(client) orelse return .err_null_parameter;

    // Copy the key material into local arrays — the caller may free or
    // overwrite the input arrays after init returns (RECON-FFI.md F1 lifetime).
    // These named locals hold live secret bytes until the handle copies them;
    // wipe every one on exit.
    var pub_key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &pub_key);
    @memcpy(&pub_key, x25519_pub.?[0..32]);
    var sec_key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &sec_key);
    @memcpy(&sec_key, x25519_sec.?[0..32]);
    var random_bytes: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &random_bytes);
    @memcpy(&random_bytes, random.?[0..32]);

    // Validate and bound the name here so the copy below always fits; an
    // empty string disables SNI/verification per include/baskingspot_tls.h (#159).
    const host: ?[]const u8 = if (host_name) |hn| std.mem.span(hn) else null;
    const host_to_use: ?[]const u8 = if (host) |h| blk: {
        if (h.len == 0) break :blk null;
        if (h.len > client_hello_mod.max_server_name_len) return .err_handshake_failure;
        break :blk h;
    } else null;

    var keypair: x25519.KeyPair = .{
        .public_key = .{ .data = pub_key },
        .secret_key = .{ .data = sec_key },
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&keypair));

    // A backend that cannot produce the P-256 half is a failure this ABI
    // reports rather than one it retries past (#88).
    var keypairs = ClientHandshake.KeyPairs.init(keypair) catch |err| return mapError(err);
    // KeyPairs owns byte-only keypairs (no backend handles to release), and
    // `ClientHandshake.init` copies it into the handle, so wiping the local
    // after the copy keeps moved backend state intact.
    defer std.crypto.secureZero(u8, std.mem.asBytes(&keypairs));
    // No chain anchor, but not no policy: the leaf's X.509v3, KeyUsage, EKU,
    // and TLS 1.3 signature-algorithm checks stay on. They run against the
    // leaf before any issuer does, and a self-issued leaf never reaches
    // verifyChainCertificateSignatureAlgorithms, so clearing them would accept
    // a clientAuth-only certificate served by a TLS server.
    // The exported name makes this explicit until verified init lands in #30.
    c.handshake = ClientHandshake.init(.{
        .keypairs = keypairs,
        // Installed below, pointing at handle-owned storage.
        .host_name = null,
        .now_sec = now_sec,
        .random = .{ .data = random_bytes },
        .insecure_no_chain_anchor = true,
        .leaf_key_storage = &c.leaf_key,
    });
    // Copy the name into handle-owned storage so the caller may free or
    // overwrite its string as soon as init returns, exactly like the key and
    // random inputs above (#159). The handle is non-copyable (baskingspot_tls.h), so the
    // self-referential slice stays valid until baskingspot_tls_client_deinit.
    if (host_to_use) |h| {
        @memcpy(c.host_name_buf[0..h.len], h);
        c.handshake.core.policy.host_name = c.host_name_buf[0..h.len];
    }
    return .ok;
}

fn clientDeinitImpl(client: ?*anyopaque) callconv(.c) BaskingspotTlsResult {
    const c = asClient(client) orelse return .err_null_parameter;
    ClientHandshake.deinit(c);
    return .ok;
}

fn clientStartImpl(
    client: ?*anyopaque,
    out: ?[*]u8,
    out_len: usize,
    out_written: ?*usize,
) callconv(.c) BaskingspotTlsResult {
    const c = asClient(client) orelse return .err_null_parameter;
    if (out == null and out_len > 0) return .err_null_parameter;
    if (out_len == 0) return .err_buffer_too_short;
    // C callers get a status for lifecycle misuse; the Zig engine's assertion
    // is an internal precondition and must not become a foreign-caller trap.
    if (ClientHandshake.state(c) != .start) return .err_invalid_state;

    const out_slice = out.?[0..out_len];
    const record = ClientHandshake.start(c, out_slice) catch |err| return mapError(err);
    if (out_written) |w| w.* = record.len;
    return .ok;
}

fn clientHandleRecordImpl(
    client: ?*anyopaque,
    record: ?[*]u8,
    record_len: usize,
    out: ?[*]u8,
    out_len: usize,
    event: ?*BaskingspotTlsEvent,
) callconv(.c) BaskingspotTlsResult {
    if (event == null) return .err_null_parameter;

    // Initialize the event before every early return so a failed call never
    // leaves the caller reading an indeterminate reply_alert.
    const e = event.?;
    e.* = .{ .type = .none, .data = null, .data_len = 0, .reply_alert = .none };

    const c = asClient(client) orelse return .err_null_parameter;
    if (record == null and record_len > 0) return .err_null_parameter;
    if (record_len == 0) return .err_buffer_too_short;
    if (out == null and out_len > 0) return .err_null_parameter;

    const record_slice: []u8 = record.?[0..record_len];
    const empty_out: [0]u8 = .{};
    const out_slice: []u8 = if (out) |o| o[0..out_len] else &empty_out;
    const ev = ClientHandshake.handleRecord(c, record_slice, out_slice) catch |err| {
        e.reply_alert = replyAlertFor(err);
        return mapError(err);
    };
    // The event starts as .none with no reply alert; only a case with bytes to
    // surface touches it, and a failure returns before this switch.
    switch (ev) {
        .application_data => |data| {
            e.type = .application_data;
            e.data = data.ptr;
            e.data_len = data.len;
        },
        .write => |data| {
            e.type = .write;
            e.data = data.ptr;
            e.data_len = data.len;
        },
        .closed => e.type = .closed,
        .none, .new_session_ticket => {},
        .key_update => |key_update| {
            if (key_update.response) |response| {
                e.type = .write;
                e.data = response.ptr;
                e.data_len = response.len;
            }
        },
    }
    return .ok;
}

fn clientCompleteWriteImpl(client: ?*anyopaque) callconv(.c) BaskingspotTlsResult {
    const c = asClient(client) orelse return .err_null_parameter;
    ClientHandshake.completeWrite(c);
    return .ok;
}

fn clientSendApplicationDataImpl(
    client: ?*anyopaque,
    plaintext: ?[*]const u8,
    plaintext_len: usize,
    out: ?[*]u8,
    out_len: usize,
    out_written: ?*usize,
) callconv(.c) BaskingspotTlsResult {
    const c = asClient(client) orelse return .err_null_parameter;
    if (plaintext == null and plaintext_len > 0) return .err_null_parameter;
    if (out == null and out_len > 0) return .err_null_parameter;
    if (out_len == 0) return .err_buffer_too_short;
    if (!ClientHandshake.isConnected(c)) return .err_not_connected;

    const pt_slice = if (plaintext) |p| p[0..plaintext_len] else &[_]u8{};
    const out_slice = out.?[0..out_len];

    const record = ClientHandshake.sendApplicationData(c, pt_slice, out_slice) catch |err|
        return mapError(err);
    if (out_written) |w| w.* = record.len;
    return .ok;
}

fn clientSendAlertImpl(
    client: ?*anyopaque,
    description: c_int,
    out: ?[*]u8,
    out_len: usize,
    out_written: ?*usize,
) callconv(.c) BaskingspotTlsResult {
    const c = asClient(client) orelse return .err_null_parameter;
    if (out == null and out_len > 0) return .err_null_parameter;
    if (out_len == 0) return .err_buffer_too_short;
    const requested = std.enums.fromInt(BaskingspotTlsAlert, description) orelse
        return .err_unknown_alert;
    if (requested == .none) return .err_unknown_alert;
    const wire_value: u8 = @intCast(@backingInt(requested));
    const wire: alert.Description = @fromBackingInt(wire_value);

    const record = ClientHandshake.sendAlert(c, wire, out.?[0..out_len]) catch |err|
        return mapError(err);
    if (out_written) |w| w.* = record.len;
    return .ok;
}

/// Largest TLS record, in bytes. Mirrors `BASKINGSPOT_TLS_MAX_RECORD_LEN` in
/// the header; `examples/c_client.c` asserts the two agree on every build, so
/// a change to `frame.max_wire_record_len` cannot leave C consumers behind.
fn maxRecordLenImpl() callconv(.c) usize {
    return frame.max_wire_record_len;
}

fn clientIsConnectedImpl(client: ?*anyopaque) callconv(.c) bool {
    const c = asClient(client) orelse return false;
    return ClientHandshake.isConnected(c);
}

fn clientSelectedAlpnImpl(
    client: ?*anyopaque,
    out_ptr: ?*[*]const u8,
    out_len: ?*usize,
) callconv(.c) BaskingspotTlsResult {
    const c = asClient(client) orelse return .err_null_parameter;
    if (out_ptr == null or out_len == null) return .err_null_parameter;

    const alpn = ClientHandshake.selectedAlpnProtocol(c) orelse return .err_not_connected;
    out_ptr.?.* = alpn.ptr;
    out_len.?.* = alpn.len;
    return .ok;
}

// Exports
comptime {
    @export(&versionImpl, .{ .name = "baskingspot_tls_version" });
    @export(&clientSizeImpl, .{ .name = "baskingspot_tls_client_size" });
    @export(&clientAlignImpl, .{ .name = "baskingspot_tls_client_align" });
    @export(&clientInitInsecureImpl, .{ .name = "baskingspot_tls_client_init_insecure" });
    @export(&clientDeinitImpl, .{ .name = "baskingspot_tls_client_deinit" });
    @export(&clientStartImpl, .{ .name = "baskingspot_tls_client_start" });
    @export(&clientHandleRecordImpl, .{ .name = "baskingspot_tls_client_handle_record" });
    @export(&clientCompleteWriteImpl, .{ .name = "baskingspot_tls_client_complete_write" });
    @export(&clientSendApplicationDataImpl, .{
        .name = "baskingspot_tls_client_send_application_data",
    });
    @export(&clientSendAlertImpl, .{ .name = "baskingspot_tls_client_send_alert" });
    @export(&clientIsConnectedImpl, .{ .name = "baskingspot_tls_client_is_connected" });
    @export(&clientSelectedAlpnImpl, .{ .name = "baskingspot_tls_client_selected_alpn" });
    @export(&maxRecordLenImpl, .{ .name = "baskingspot_tls_max_record_len" });
}

// Tests
//
// The tests drive a FULL client handshake against an in-memory ServerHandshake
// through the C ABI shims on the client side, mirroring the pattern in
// examples/in_memory_handshake.zig. The server side uses the native Zig API
// directly (server-side C ABI is deferred per #30).

test "capi: baskingspot_tls_version returns the package version" {
    const v = versionImpl();
    try testing.expect(v[0] != 0);
    try testing.expectEqualStrings(build_options.version, std.mem.span(v));
}

// The C ABI initializes the event on every return, including the early
// zero-length record rejection, so reply_alert is never indeterminate.
test "capi: zero-length record initializes event before returning" {
    var storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    var record: [1]u8 = .{0};
    var out: [64]u8 = undefined;
    var event: BaskingspotTlsEvent = undefined;
    @memset(std.mem.asBytes(&event), 0xaa);
    try testing.expectEqual(.err_buffer_too_short, clientHandleRecordImpl(
        &storage,
        &record,
        0,
        &out,
        out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.none, event.type);
    try testing.expect(event.data == null);
    try testing.expectEqual(@as(usize, 0), event.data_len);
    try testing.expectEqual(BaskingspotTlsAlert.none, event.reply_alert);
}

test "capi: insecure client init is explicitly named" {
    try testing.expect(@hasDecl(CApi, "clientInitInsecureImpl"));
    try testing.expect(!@hasDecl(CApi, "clientInitImpl"));
}

test "capi: size and alignment are non-zero and sane" {
    const sz = clientSizeImpl();
    const al = clientAlignImpl();
    try testing.expect(sz > 0);
    try testing.expect(al > 0);
    try testing.expect(al <= @alignOf(ClientHandshake));
    // Alignment must be a power of two.
    try testing.expect(al & (al - 1) == 0);
}

// C ABI invariant: a second start is a lifecycle error, not a Zig assertion.
test "capi: start twice returns invalid state" {
    var storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    const keypair: x25519.KeyPair = try .generate();
    const random: Random = .{ .data = @splat(0x42) };
    try testing.expectEqual(.ok, clientInitInsecureImpl(
        &storage,
        &keypair.public_key.data,
        &keypair.secret_key.data,
        "ztls.server.test",
        &random.data,
        0,
    ));
    defer _ = clientDeinitImpl(&storage);
    var out: [2048]u8 = undefined;
    var written: usize = 0;
    try testing.expectEqual(.ok, clientStartImpl(&storage, &out, out.len, &written));
    try testing.expectEqual(
        .err_invalid_state,
        clientStartImpl(&storage, &out, out.len, &written),
    );
}

test "capi: NULL parameters are rejected" {
    // baskingspot_tls_client_init_insecure with NULL client
    var dummy: [32]u8 = @splat(0);
    try testing.expectEqual(.err_null_parameter, clientInitInsecureImpl(
        null,
        &dummy,
        &dummy,
        "test",
        &dummy,
        0,
    ));

    // baskingspot_tls_client_start with NULL client
    var out: [1024]u8 = undefined;
    var written: usize = 0;
    try testing.expectEqual(.err_null_parameter, clientStartImpl(
        null,
        &out,
        out.len,
        &written,
    ));

    // baskingspot_tls_client_deinit with NULL
    try testing.expectEqual(.err_null_parameter, clientDeinitImpl(null));

    // baskingspot_tls_client_is_connected with NULL returns false
    try testing.expect(!clientIsConnectedImpl(null));
}

// RFC 8446 §4.1.2 — ClientHello with a valid keypair and random.
test "capi: full client handshake through the C ABI" {
    // Server setup (native Zig API — server-side C ABI deferred per #30).
    const cert_der: []const u8 = &fixtures.server_ecdsa_cert_der;
    const scalar: []const u8 = &fixtures.server_ecdsa_scalar;

    var signer: signature.PrivateKey = try .fromP256Scalar(scalar[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();

    const server_keypair: x25519.KeyPair = try .generate();
    const client_keypair: x25519.KeyPair = try .generate();

    const client_random: Random = .{ .data = @splat(0x42) };
    const server_random: Random = .{ .data = @splat(0x37) };

    // Client setup via C ABI
    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;

    const init_result = clientInitInsecureImpl(
        &client_storage,
        &client_keypair.public_key.data,
        &client_keypair.secret_key.data,
        "ztls.server.test",
        &client_random.data,
        0,
    );
    try testing.expectEqual(.ok, init_result);

    // deinit via C ABI on cleanup
    defer {
        _ = clientDeinitImpl(&client_storage);
    }

    // Server setup (native Zig)
    var server: ServerHandshake = .init(
        .{ .credentials = .{ .single = try .init(.init(&.{cert_der}), signer_api) } },
        .{
            .keypairs = try .init(server_keypair),
            .random = server_random,
        },
    );
    defer server.deinit();

    var server_out: ServerHandshake.OutBuffer = .empty;
    var flight: ServerHandshake.FlightBuffer = .empty;

    // 1. ClientHello via C ABI
    var client_out: [frame.max_wire_record_len]u8 = undefined;
    var out_written: usize = 0;
    try testing.expectEqual(.ok, clientStartImpl(
        asClient(&client_storage) orelse unreachable,
        &client_out,
        client_out.len,
        &out_written,
    ));
    const ch_record = client_out[0..out_written];
    try testing.expect(out_written > 0);
    // RFC 8446 §5.1 — record header: content_type=handshake(0x16),
    // legacy_version=0x0303.
    try testing.expectEqual(@as(u8, 0x16), ch_record[0]);
    try testing.expectEqual(@as(u8, 0x03), ch_record[1]);
    try testing.expectEqual(@as(u8, 0x03), ch_record[2]);

    _ = clientCompleteWriteImpl(&client_storage);

    // 2. ServerHello (server consumes ClientHello)
    const sh_record = try server.acceptClientHello(ch_record, &server_out.buffer);
    server.completeWrite();

    // 3. Client installs handshake keys from ServerHello
    // processServerHello is not exposed through the C ABI in this slice;
    // it's an intermediate step that the full handle_record path handles
    // internally. But in the in_memory_handshake example, the client calls
    // processServerHello directly. The C ABI's handle_record expects a
    // full record, and the client is in wait_sh state — so we feed the
    // ServerHello record through handle_record.
    //
    // However, processServerHello is a separate call in the Zig API, and
    // the C ABI handle_record does NOT call processServerHello — it calls
    // processHandshakeRecord which handles the wait_sh state by parsing
    // ServerHello directly. Let's verify this works.
    var event: BaskingspotTlsEvent = undefined;
    var client_out2: [frame.max_wire_record_len]u8 = undefined;

    // Copy sh_record into a mutable buffer for handle_record.
    var sh_buf: [frame.max_wire_record_len]u8 = undefined;
    @memcpy(sh_buf[0..sh_record.len], sh_record);

    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &sh_buf,
        sh_record.len,
        &client_out2,
        client_out2.len,
        &event,
    ));
    // After ServerHello, the client should be in wait_ee (no event to surface).
    try testing.expectEqual(BaskingspotTlsEventType.none, event.type);

    // 4. Server sends authenticated flight
    const flight_record = (try server.sendServerFlightBuffered(&flight)).?;
    server.completeWrite();

    // 5. Client processes the encrypted flight
    var flight_buf: [frame.max_wire_record_len]u8 = undefined;
    @memcpy(flight_buf[0..flight_record.len], flight_record);

    var event2: BaskingspotTlsEvent = undefined;
    var client_out3: [frame.max_wire_record_len]u8 = undefined;
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &flight_buf,
        flight_record.len,
        &client_out3,
        client_out3.len,
        &event2,
    ));
    // The client should emit its Finished as a write event.
    try testing.expectEqual(BaskingspotTlsEventType.write, event2.type);
    try testing.expect(event2.data_len > 0);

    const client_finished_len = event2.data_len;
    _ = clientCompleteWriteImpl(&client_storage);

    // 6. Server verifies client Finished.
    // The client Finished is in client_out3 (the out buffer); event.data
    // also points into that buffer.
    const client_finished_record = client_out3[0..client_finished_len];
    try server.processClientFinished(client_finished_record);

    // 7. Verify handshake completed
    try testing.expect(clientIsConnectedImpl(&client_storage));
    try testing.expect(server.isConnected());

    // ALPN: the client does not offer ALPN through the C ABI in this slice
    // (ALPN offering from C requires a string-array parameter on init, which
    // is deferred). The server offered h2 but the client didn't offer it, so
    // no ALPN was negotiated. Verify selected_alpn returns not_connected.
    var alpn_ptr: [*]const u8 = undefined;
    var alpn_len: usize = 0;
    try testing.expectEqual(.err_not_connected, clientSelectedAlpnImpl(
        &client_storage,
        &alpn_ptr,
        &alpn_len,
    ));

    // 8. Application-data round trip
    // Client sends "ping" via C ABI.
    var app_out: [frame.max_wire_record_len]u8 = undefined;
    var app_written: usize = 0;
    try testing.expectEqual(.ok, clientSendApplicationDataImpl(
        &client_storage,
        "ping",
        4,
        &app_out,
        app_out.len,
        &app_written,
    ));
    try testing.expect(app_written > 0);
    _ = clientCompleteWriteImpl(&client_storage);

    const ping_record = app_out[0..app_written];
    try testing.expectEqualStrings("ping", try server.receiveApplicationData(ping_record));

    // Server sends "pong" (native Zig API).
    const pong_record = try server.sendApplicationData("pong", &server_out.buffer);
    server.completeWrite();

    // Client receives "pong" via C ABI.
    var pong_buf: [frame.max_wire_record_len]u8 = undefined;
    @memcpy(pong_buf[0..pong_record.len], pong_record);

    var app_event: BaskingspotTlsEvent = undefined;
    var app_out2: [frame.max_wire_record_len]u8 = undefined;
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &pong_buf,
        pong_record.len,
        &app_out2,
        app_out2.len,
        &app_event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.application_data, app_event.type);
    try testing.expectEqualStrings("pong", app_event.data.?[0..app_event.data_len]);
}

test "capi: send_application_data before connected fails" {
    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    const kp: x25519.KeyPair = try .generate();
    var rand: Random = .{ .data = @splat(0x55) };

    _ = clientInitInsecureImpl(
        &client_storage,
        &kp.public_key.data,
        &kp.secret_key.data,
        "x",
        &rand.data,
        0,
    );
    defer _ = clientDeinitImpl(&client_storage);

    var out: [1024]u8 = undefined;
    var written: usize = 0;
    const result = clientSendApplicationDataImpl(
        &client_storage,
        "test",
        4,
        &out,
        out.len,
        &written,
    );
    // Not connected — should fail with handshake_failure or not_connected.
    try testing.expect(result != .ok);
}

fn connectClientAndServerForTest(
    client_storage: *[@sizeOf(CapiClient)]u8,
    server: *ServerHandshake,
) !void {
    var signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer signer.deinit();

    const client_keypair: x25519.KeyPair = try .generate();
    const client_random: Random = .{ .data = @splat(0x42) };
    const init_result = clientInitInsecureImpl(
        client_storage,
        &client_keypair.public_key.data,
        &client_keypair.secret_key.data,
        "ztls.server.test",
        &client_random.data,
        0,
    );
    try testing.expectEqual(.ok, init_result);

    server.* = .init(
        .{},
        .{
            .keypairs = try .init(try x25519.KeyPair.generate()),
            .random = .{ .data = @splat(0x37) },
        },
    );
    server.server_credentials = .{ .single = try .init(
        .init(&.{&fixtures.server_ecdsa_cert_der}),
        signer.signer(),
    ) };

    var client_out: [frame.max_wire_record_len]u8 = undefined;
    var client_written: usize = 0;
    try testing.expectEqual(.ok, clientStartImpl(
        client_storage,
        &client_out,
        client_out.len,
        &client_written,
    ));
    _ = clientCompleteWriteImpl(client_storage);

    try finishHandshakeForTest(
        client_storage,
        server,
        client_out[0..client_written],
        &client_out,
    );
}

fn finishHandshakeForTest(
    client_storage: *[@sizeOf(CapiClient)]u8,
    server: *ServerHandshake,
    client_hello: []const u8,
    client_out: []u8,
) !void {
    var server_out: ServerHandshake.OutBuffer = .empty;
    const server_hello = try server.acceptClientHello(client_hello, &server_out.buffer);
    server.completeWrite();

    var record: [frame.max_wire_record_len]u8 = undefined;
    @memcpy(record[0..server_hello.len], server_hello);
    var event: BaskingspotTlsEvent = undefined;
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        client_storage,
        &record,
        server_hello.len,
        client_out.ptr,
        client_out.len,
        &event,
    ));

    var flight: ServerHandshake.FlightBuffer = .empty;
    const server_flight = (try server.sendServerFlightBuffered(&flight)).?;
    server.completeWrite();
    @memcpy(record[0..server_flight.len], server_flight);
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        client_storage,
        &record,
        server_flight.len,
        client_out.ptr,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.write, event.type);
    _ = clientCompleteWriteImpl(client_storage);
    try server.processClientFinished(client_out[0..event.data_len]);
    try testing.expect(clientIsConnectedImpl(client_storage));
    try testing.expect(server.isConnected());
}

// RFC 8446 §4.6.3 — a requested peer KeyUpdate produces a response record
// that the C caller must write and acknowledge before continuing.
test "capi: KeyUpdate response is surfaced as a write event" {
    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    var server: ServerHandshake = undefined;
    try connectClientAndServerForTest(&client_storage, &server);
    defer _ = clientDeinitImpl(&client_storage);
    defer server.deinit();

    var server_out: [128]u8 = undefined;
    const update = try server.sendKeyUpdate(&server_out, .update_requested);
    server.completeWrite();
    var update_record: [128]u8 = undefined;
    @memcpy(update_record[0..update.len], update);

    var client_out: [128]u8 = undefined;
    var event: BaskingspotTlsEvent = undefined;
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &update_record,
        update.len,
        &client_out,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.write, event.type);
    try testing.expect(event.data_len > 0);
    try testing.expectEqualSlices(
        u8,
        client_out[0..event.data_len],
        event.data.?[0..event.data_len],
    );

    var response_record: [128]u8 = undefined;
    @memcpy(response_record[0..event.data_len], event.data.?[0..event.data_len]);
    _ = clientCompleteWriteImpl(&client_storage);
    const server_event = try server.handleRecord(
        response_record[0..event.data_len],
        &server_out,
    );
    try testing.expect(server_event == .key_update);

    const after = try server.sendApplicationData("after", &server_out);
    server.completeWrite();
    @memcpy(update_record[0..after.len], after);
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &update_record,
        after.len,
        &client_out,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.application_data, event.type);
    try testing.expectEqualStrings("after", event.data.?[0..event.data_len]);
}

// RFC 8446 §4.6.3, §5.2 — handle_record decrypts in place before encrypting a
// KeyUpdate response; a too-small out is reported after that work and is not
// retryable with a larger buffer (the input bytes are now plaintext).
test "capi: too-small out on a KeyUpdate response is not retryable" {
    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    var server: ServerHandshake = undefined;
    try connectClientAndServerForTest(&client_storage, &server);
    defer _ = clientDeinitImpl(&client_storage);
    defer server.deinit();

    var server_out: [128]u8 = undefined;
    const update = try server.sendKeyUpdate(&server_out, .update_requested);
    server.completeWrite();
    var input: [128]u8 = undefined;
    @memcpy(input[0..update.len], update);

    var small_out: [4]u8 = undefined;
    var event: BaskingspotTlsEvent = undefined;
    try testing.expectEqual(.err_buffer_too_short, clientHandleRecordImpl(
        &client_storage,
        &input,
        update.len,
        &small_out,
        small_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.none, event.type);

    var out: [frame.max_wire_record_len]u8 = undefined;
    try testing.expectEqual(.err_handshake_failure, clientHandleRecordImpl(
        &client_storage,
        &input,
        update.len,
        &out,
        out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsAlert.bad_record_mac, event.reply_alert);
}

// RFC 8446 §4.6.3 — update_not_requested has no response and therefore must
// not set the pending-write interlock.
test "capi: KeyUpdate without response maps to none without pending write" {
    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    var server: ServerHandshake = undefined;
    try connectClientAndServerForTest(&client_storage, &server);
    defer _ = clientDeinitImpl(&client_storage);
    defer server.deinit();

    var server_out: [128]u8 = undefined;
    const update = try server.sendKeyUpdate(&server_out, .update_not_requested);
    server.completeWrite();
    var input: [128]u8 = undefined;
    @memcpy(input[0..update.len], update);

    var client_out: [128]u8 = undefined;
    var event: BaskingspotTlsEvent = undefined;
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &input,
        update.len,
        &client_out,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.none, event.type);

    const still_open = try server.sendApplicationData("open", &server_out);
    server.completeWrite();
    @memcpy(input[0..still_open.len], still_open);
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &input,
        still_open.len,
        &client_out,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.application_data, event.type);
    try testing.expectEqualStrings("open", event.data.?[0..event.data_len]);
}

// RFC 8446 §4.6.1 — an ignored NewSessionTicket has no write response and
// must not leave the C client blocked by the pending-write interlock.
test "capi: NewSessionTicket maps to none without pending write" {
    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    var server: ServerHandshake = undefined;
    try connectClientAndServerForTest(&client_storage, &server);
    defer _ = clientDeinitImpl(&client_storage);
    defer server.deinit();

    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var server_out: [128]u8 = undefined;
    const ticket_record = try server.tx.encrypt(.handshake, &ticket, &server_out);
    var input: [128]u8 = undefined;
    @memcpy(input[0..ticket_record.len], ticket_record);

    var client_out: [128]u8 = undefined;
    var event: BaskingspotTlsEvent = undefined;
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &input,
        ticket_record.len,
        &client_out,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.none, event.type);

    const after = try server.sendApplicationData("after", &server_out);
    server.completeWrite();
    @memcpy(input[0..after.len], after);
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        &client_storage,
        &input,
        after.len,
        &client_out,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.application_data, event.type);
    try testing.expectEqualStrings("after", event.data.?[0..event.data_len]);
}

// #159 test helper: drive a full handshake between a C-ABI client handle
// (already initialized in client_storage) and a native-Zig server, asserting
// the client connects. The fixture certificate's SAN is "ztls.server.test",
// so hostname verification only passes when the engine verifies the name
// captured at init.
fn expectCapiClientConnects(client_storage: anytype) !void {
    const cert_der: []const u8 = &fixtures.server_ecdsa_cert_der;
    const scalar: []const u8 = &fixtures.server_ecdsa_scalar;

    var signer: signature.PrivateKey = try .fromP256Scalar(scalar[0..32]);
    defer signer.deinit();

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(try .generate()),
            .random = .{ .data = @splat(0x37) },
        },
    );
    defer server.deinit();
    server.server_credentials = .{ .single = try .init(.init(&.{cert_der}), signer.signer()) };

    var server_out: ServerHandshake.OutBuffer = .empty;
    var flight: ServerHandshake.FlightBuffer = .empty;
    var client_out: [frame.max_wire_record_len]u8 = undefined;
    var event: BaskingspotTlsEvent = undefined;

    var out_written: usize = 0;
    try testing.expectEqual(.ok, clientStartImpl(
        client_storage,
        &client_out,
        client_out.len,
        &out_written,
    ));
    _ = clientCompleteWriteImpl(client_storage);

    const sh_record = try server.acceptClientHello(client_out[0..out_written], &server_out.buffer);
    server.completeWrite();
    var sh_buf: [frame.max_wire_record_len]u8 = undefined;
    @memcpy(sh_buf[0..sh_record.len], sh_record);
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        client_storage,
        &sh_buf,
        sh_record.len,
        &client_out,
        client_out.len,
        &event,
    ));

    const flight_record = (try server.sendServerFlightBuffered(&flight)).?;
    server.completeWrite();
    var flight_buf: [frame.max_wire_record_len]u8 = undefined;
    @memcpy(flight_buf[0..flight_record.len], flight_record);
    try testing.expectEqual(.ok, clientHandleRecordImpl(
        client_storage,
        &flight_buf,
        flight_record.len,
        &client_out,
        client_out.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsEventType.write, event.type);
    _ = clientCompleteWriteImpl(client_storage);
    try server.processClientFinished(client_out[0..event.data_len]);

    try testing.expect(clientIsConnectedImpl(client_storage));
    try testing.expect(server.isConnected());
}

// #159 — baskingspot_tls_client_init_insecure copies host_name into handle-owned
// storage: overwriting the caller's buffer after init must not change SNI or
// hostname verification. The pre-fix engine kept the borrowed pointer, so the
// overwritten bytes ("X...") failed verifyHostName against the fixture SAN.
test "capi: host_name is copied at init; caller storage may be overwritten" {
    const client_keypair: x25519.KeyPair = try .generate();
    const client_random: Random = .{ .data = @splat(0x42) };

    var host_buf: [64]u8 = @splat(0);
    const name: [:0]const u8 = "ztls.server.test";
    @memcpy(host_buf[0 .. name.len + 1], name[0 .. name.len + 1]);

    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    try testing.expectEqual(.ok, clientInitInsecureImpl(
        &client_storage,
        &client_keypair.public_key.data,
        &client_keypair.secret_key.data,
        host_buf[0..name.len :0].ptr,
        &client_random.data,
        0,
    ));
    defer _ = clientDeinitImpl(&client_storage);

    // The contract (baskingspot_tls.h) permits this immediately after init returns.
    @memset(&host_buf, 'X');

    try expectCapiClientConnects(&client_storage);
}

// #159 — an empty host_name disables SNI and hostname verification (the
// header's documented behavior); the handshake completes without SNI.
test "capi: empty host_name disables SNI and still connects" {
    const client_keypair: x25519.KeyPair = try .generate();
    const client_random: Random = .{ .data = @splat(0x42) };

    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    try testing.expectEqual(.ok, clientInitInsecureImpl(
        &client_storage,
        &client_keypair.public_key.data,
        &client_keypair.secret_key.data,
        "",
        &client_random.data,
        0,
    ));
    defer _ = clientDeinitImpl(&client_storage);

    try expectCapiClientConnects(&client_storage);
}

// #159 — host_name is bounded by client_hello_mod.max_server_name_len (253);
// longer names are rejected at init.
test "capi: host_name longer than 253 bytes is rejected" {
    const client_keypair: x25519.KeyPair = try .generate();
    const client_random: Random = .{ .data = @splat(0x42) };

    var host_buf: [300]u8 = @splat('a');
    host_buf[254] = 0; // 254-byte name: one over the limit

    var client_storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    try testing.expectEqual(.err_handshake_failure, clientInitInsecureImpl(
        &client_storage,
        &client_keypair.public_key.data,
        &client_keypair.secret_key.data,
        host_buf[0..254 :0].ptr,
        &client_random.data,
        0,
    ));
}

fn fuzzCapiCall(storage: *[@sizeOf(CapiClient)]u8, input: []const u8) !void {
    var record_buf: [frame.max_wire_record_len]u8 = undefined;
    const record_len = @min(input.len, record_buf.len);
    @memcpy(record_buf[0..record_len], input[0..record_len]);
    var out: [frame.max_wire_record_len]u8 = undefined;
    var written: usize = 0;
    var event: BaskingspotTlsEvent = undefined;
    const selector = if (input.len == 0) 0 else input[0] % 7;
    switch (selector) {
        0 => {
            _ = clientStartImpl(storage, &out, out.len, &written);
        },
        1 => {
            _ = clientStartImpl(storage, &out, out.len, &written);
            _ = clientCompleteWriteImpl(storage);
            _ = clientHandleRecordImpl(storage, &record_buf, record_len, &out, out.len, &event);
        },
        2 => {
            try testing.expectEqual(.err_null_parameter, clientHandleRecordImpl(
                storage,
                null,
                1,
                null,
                1,
                &event,
            ));
        },
        3 => {
            const result = clientSendApplicationDataImpl(
                storage,
                &record_buf,
                record_len,
                &out,
                out.len,
                &written,
            );
            try testing.expect(result != .ok);
        },
        4 => {
            try testing.expectEqual(.err_null_parameter, clientSelectedAlpnImpl(
                storage,
                null,
                &written,
            ));
        },
        5 => {
            const description: c_int = if (input.len == 0) 0 else input[0];
            _ = clientSendAlertImpl(storage, description, &out, out.len, &written);
            _ = clientSendAlertImpl(null, description, &out, out.len, &written);
            try testing.expectEqual(
                .err_unknown_alert,
                clientSendAlertImpl(storage, 9999, &out, out.len, &written),
            );
        },
        else => {
            _ = clientCompleteWriteImpl(storage);
            _ = clientStartImpl(storage, &out, out.len, &written);
            const result = clientStartImpl(storage, &out, out.len, &written);
            try testing.expect(result != .ok);
        },
    }
}

fn fuzzCapi(_: void, input: []const u8) !void {
    try testing.expectEqual(.err_null_parameter, clientStartImpl(null, null, 1, null));
    try testing.expectEqual(.err_null_parameter, clientDeinitImpl(null));
    var storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    const public_key: [32]u8 = @splat(0x11);
    const secret_key: [32]u8 = @splat(0x22);
    const random: [32]u8 = @splat(0x33);
    const initialized = clientInitInsecureImpl(
        &storage,
        &public_key,
        &secret_key,
        "fuzz.invalid",
        &random,
        0,
    );
    if (initialized != .ok) return error.FuzzSetupFailed;
    defer _ = clientDeinitImpl(&storage);
    try fuzzCapiCall(&storage, input);
}

// C ABI invariant (#30): null pointers, zero/bogus lengths, and calls in the
// wrong lifecycle state return an error without panicking; record bytes remain
// bounded by caller-owned storage. Arbitrary non-null addresses are outside the
// ABI contract and cannot be made safe by a shim.
test "fuzz: C ABI input boundaries and call order" {
    try fuzz_compat.fuzzBytes(fuzzCapi, {}, .{
        .corpus = &.{
            &.{ 0x01, 0x16, 0x03, 0x03, 0x00, 0x00 },
            &.{0x00},
            &.{0x02},
            &.{ 0x03, 0x01 },
            &.{0x04},
            &.{0x05},
            &.{},
        },
    });
}

// #256 — the ABI never reads the clock, and "insecure" means no chain anchor:
// the leaf purpose policy survives. Both are visible in the handle's policy,
// which a C caller cannot inspect from the header.
test "capi: init installs the caller's clock and keeps the leaf purpose policy" {
    var storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    const keypair: x25519.KeyPair = try .generate();
    const random: Random = .{ .data = @splat(0x42) };
    const now_sec = 1_800_000_000;
    try testing.expectEqual(.ok, clientInitInsecureImpl(
        &storage,
        &keypair.public_key.data,
        &keypair.secret_key.data,
        "ztls.server.test",
        &random.data,
        now_sec,
    ));
    defer _ = clientDeinitImpl(&storage);

    const policy = asClient(&storage).?.core.policy;
    try testing.expectEqual(@as(i64, now_sec), policy.now_sec);
    try testing.expectEqual(.server_auth, policy.leaf_usage);
    try testing.expect(policy.insecure_no_chain_anchor);
}

// RFC 8446 §6 — the C enum and the engine's description enum are one list with
// two spellings; a drift here sends a different alert than the Zig API would.
test "capi: baskingspot_tls_alert mirrors alert.Description" {
    const wire = @typeInfo(alert.Description).@"enum";
    const c = @typeInfo(BaskingspotTlsAlert).@"enum";
    // Every wire description plus the C ABI's own none.
    try testing.expectEqual(wire.field_names.len + 1, c.field_names.len);
    inline for (wire.field_names, wire.field_values) |name, value| {
        try testing.expectEqual(@as(c_int, value), @backingInt(@field(BaskingspotTlsAlert, name)));
    }
}

// RFC 8446 §6.1 — a close_notify is a warning-level alert with a two-byte
// body, plaintext before the handshake keys exist.
test "capi: send_alert writes a plaintext alert record before the handshake" {
    var storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    const keypair: x25519.KeyPair = try .generate();
    const random: Random = .{ .data = @splat(0x42) };
    try testing.expectEqual(.ok, clientInitInsecureImpl(
        &storage,
        &keypair.public_key.data,
        &keypair.secret_key.data,
        "ztls.server.test",
        &random.data,
        0,
    ));
    defer _ = clientDeinitImpl(&storage);

    var out: [64]u8 = undefined;
    var written: usize = 0;
    try testing.expectEqual(.ok, clientSendAlertImpl(
        &storage,
        @backingInt(BaskingspotTlsAlert.close_notify),
        &out,
        out.len,
        &written,
    ));
    const expected = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x00 };
    try testing.expectEqualSlices(u8, &expected, out[0..written]);
    _ = clientCompleteWriteImpl(&storage);

    // The wire value is the description; none is not a description.
    try testing.expectEqual(.err_unknown_alert, clientSendAlertImpl(
        &storage,
        @backingInt(BaskingspotTlsAlert.none),
        &out,
        out.len,
        &written,
    ));
    try testing.expectEqual(.err_unknown_alert, clientSendAlertImpl(
        &storage,
        300,
        &out,
        out.len,
        &written,
    ));
}

// RFC 8446 §6.2 — a peer alert forbids a reply, so the C caller is told to
// send nothing; every other engine failure names its own alert.
test "capi: a failed handle_record carries the alert to send" {
    var storage: [@sizeOf(CapiClient)]u8 align(@alignOf(CapiClient)) = undefined;
    const keypair: x25519.KeyPair = try .generate();
    const random: Random = .{ .data = @splat(0x42) };
    try testing.expectEqual(.ok, clientInitInsecureImpl(
        &storage,
        &keypair.public_key.data,
        &keypair.secret_key.data,
        "ztls.server.test",
        &random.data,
        0,
    ));
    defer _ = clientDeinitImpl(&storage);

    var out: [frame.max_wire_record_len]u8 = undefined;
    var written: usize = 0;
    try testing.expectEqual(.ok, clientStartImpl(&storage, &out, out.len, &written));
    _ = clientCompleteWriteImpl(&storage);

    var outgoing: [frame.max_wire_record_len]u8 = undefined;
    var event: BaskingspotTlsEvent = undefined;

    // A fatal handshake_failure from the peer: the engine reports the alert and
    // the C ABI must not ask for a second one.
    var peer_alert = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
    try testing.expectEqual(.err_peer_alert, clientHandleRecordImpl(
        &storage,
        &peer_alert,
        peer_alert.len,
        &outgoing,
        outgoing.len,
        &event,
    ));
    try testing.expectEqual(BaskingspotTlsAlert.none, event.reply_alert);

    // A message the client cannot place names the alert the Zig API would send.
    var unknown_message = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x04, 0x7f, 0x00, 0x00, 0x00 };
    try testing.expect(clientHandleRecordImpl(
        &storage,
        &unknown_message,
        unknown_message.len,
        &outgoing,
        outgoing.len,
        &event,
    ) != .ok);
    try testing.expectEqual(replyAlertFor(error.UnexpectedMessage), event.reply_alert);
    try testing.expect(event.reply_alert != .none);
}
