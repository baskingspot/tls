//! Round-trip tests for the tls-std public API.
//!
//! These live outside `root.zig` because they need certificate fixtures, and
//! the library module must not carry a test-fixture dependency into consumer
//! builds. Everything here goes through the public surface only.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const net = Io.net;
const mem = std.mem;
const posix = std.posix;
const testing = std.testing;
const builtin = @import("builtin");

const fixtures = @import("fixtures");
const tls_core = @import("tls");
const tls = @import("tls_std");

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
const frame = tls_core.frame;

const test_cert_der: []const u8 = &fixtures.server_ecdsa_cert_der;
const test_scalar: []const u8 = &fixtures.server_ecdsa_scalar;
const test_host = "ztls.server.test";
const client_cert_der: []const u8 = &fixtures.client_ecdsa_cert_der;
const client_scalar: []const u8 = &fixtures.client_ecdsa_scalar;

/// A client that retains the peer chain, to exercise `info().peer_chain`.
const IntrospectingClient = tls.ClientWith(.{
    .peer_chain_storage = tls_core.ClientHandshake.recommended_handshake_storage,
});

/// A client that reserves storage for fragmented post-handshake records.
const ReassemblingClient = tls.ClientWith(.{
    .post_handshake_reassembly_storage = 256,
});

fn testIo() Io {
    return testing.io;
}

/// Zig 0.17 replaced `VTable.netRead`/`netWrite` with `Io.operate`. The
/// harness intercepts the same two calls through whichever surface exists.
const direct_stream_io = @hasField(Io.VTable, "netRead");

/// Wrap a raw fd as a `net.Stream`. The address is unused by the read/write
/// vtable hooks tls-std drives.
fn streamFor(fd: posix.fd_t) net.Stream {
    return .{ .socket = .{ .handle = fd, .address = .{ .ip4 = undefined } } };
}

fn socketPair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds),
    );
    // On Darwin a write to a peer-closed socket raises SIGPIPE, and no test
    // runner suppresses it under 0.16, so a server thread that writes after
    // the client closes kills the whole suite — whether a given run hits
    // that race is scheduling luck (found by the ztest adoption turning a
    // latent hazard into a red macOS lane). Suppress it at the socket so the
    // write fails with EPIPE the way the test's error handling expects.
    if (builtin.os.tag == .macos) {
        const opt = mem.toBytes(@as(c_int, 1));
        for (fds) |fd|
            try posix.setsockopt(fd, posix.SOL.SOCKET, std.c.SO.NOSIGPIPE, &opt);
    }
    return fds;
}

test "option preflight reports hybrid policy faults without a socket" {
    const client_options: tls.Client.Options = .{
        .host = test_host,
        .verify = .insecure,
        .hybrid = .{ .supported_groups = &.{}, .initial_key_share = .x25519_mlkem768 },
    };
    try testing.expectError(error.InvalidHybridPolicy, client_options.validate());

    var key: tls_core.signature.PrivateKey = try .fromP256Scalar(@ptrCast(test_scalar[0..32]));
    defer key.deinit();
    const server_options: tls.Server.Options = .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
        .hybrid_groups = &.{ .x25519_mlkem768, .x25519_mlkem768 },
    };
    try testing.expectError(error.InvalidHybridPolicy, server_options.validate());

    // RFC 8449 §4 — record_size_limit must fit RFC 8446 §5.2's inner plaintext.
    const small_client: tls.Client.Options = .{
        .verify = .insecure,
        .record_size_limit = 63,
    };
    try testing.expectError(error.RecordSizeLimitTooSmall, small_client.validate());
    const large_client: tls.Client.Options = .{
        .verify = .insecure,
        .record_size_limit = frame.max_plaintext_len + 2,
    };
    try testing.expectError(error.RecordSizeLimitTooLarge, large_client.validate());
    const small_server: tls.Server.Options = .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
        .record_size_limit = 63,
    };
    try testing.expectError(error.InvalidRecordSizeLimit, small_server.validate());
    const large_server: tls.Server.Options = .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
        .record_size_limit = frame.max_plaintext_len + 2,
    };
    try testing.expectError(error.InvalidRecordSizeLimit, large_server.validate());
}

// RFC 8449 §4 — out-of-range record_size_limit is rejected before any wire
// I/O: connect and accept map validation faults to InvalidOptions.
test "record_size_limit: out-of-range is InvalidOptions before wire I/O" {
    const io = testIo();
    {
        const fds = try socketPair();
        defer _ = std.c.close(fds[1]);
        var conn: tls.Client = undefined;
        var scratch: tls.Client.Scratch = .init;
        try testing.expectError(error.InvalidOptions, conn.connect(io, streamFor(fds[0]), .{
            .host = test_host,
            .verify = .insecure,
            .record_size_limit = frame.max_plaintext_len + 2,
        }, &scratch));
        conn.deinit();
    }
    {
        const fds = try socketPair();
        defer _ = std.c.close(fds[0]);
        var key: tls_core.signature.PrivateKey = try .fromP256Scalar(
            @ptrCast(test_scalar[0..32]),
        );
        defer key.deinit();
        var conn: tls.Server = undefined;
        var scratch: tls.Server.Scratch = .init;
        try testing.expectError(error.InvalidOptions, conn.accept(io, streamFor(fds[1]), .{
            .cert_chain = &.{test_cert_der},
            .signer = key.signer(),
            .record_size_limit = 63,
        }, &scratch));
        conn.deinit();
    }
}

fn sleepMs(ms: u64) void {
    var ts: posix.timespec = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&ts, null);
}

// ───────────────────────────────
// Scripted server thread
// ───────────────────────────────

/// What the test server does after the handshake. Each step is one flush, so
/// `.send` maps to one TLS record and the client sees the record boundaries the
/// step list describes.
const Step = union(enum) {
    /// Write bytes and flush: one TLS record.
    send: []const u8,
    /// Read exactly this many bytes before continuing.
    expect_bytes: usize,
    /// Read until close_notify / EOF, accumulating into `read_total`.
    drain,
    /// Hostile peer: emit N zero-length `application_data` records, which
    /// RFC 8446 §5.1 permits and rate-limits nowhere. Goes through the engine
    /// directly because the public Writer (correctly) drops empty writes.
    send_empty_records: usize,
    /// Send a post-handshake KeyUpdate. RFC 8446 §4.6.3.
    send_key_update: tls_core.ServerHandshake.KeyUpdateRequest,
    /// Send one KeyUpdate split across two records, then ratchet TX.
    send_fragmented_key_update,
    /// Hostile peer: emit a record whose ciphertext has one flipped bit, so the
    /// AEAD tag cannot verify. RFC 8446 §5.2.
    send_corrupt_record,
    /// Hostile peer: one corrupted record followed by one valid application
    /// record in the same write, so both arrive in one transport read.
    send_corrupt_then: []const u8,
    /// Read until the peer's alert arrives; assert the wrapper latched
    /// `TlsAlertReceived` and recorded this alert description.
    expect_peer_alert: tls_core.alert.Description,
    /// Move the server RX sequence to this value after the handshake, so a
    /// test can place the peer's TX sequence near the AEAD usage limit.
    set_rx_seq: u64,
    /// Abort with a fatal alert instead of close_notify. RFC 8446 §6.2.
    send_fatal_alert: tls_core.alert.Description,
    /// Hostile peer: bytes that are not a well-formed TLS record. Written
    /// straight to the socket, framing included, so a test can put a broken
    /// header where a real one belongs.
    send_raw: []const u8,
    /// One encrypted application record carrying `data`, followed by `raw`,
    /// in a single `write`. The payload is under the smallest MSS, so it
    /// travels as one segment and one read on the peer delivers both. Two
    /// writes carrying the same bytes would be two segments, and whether they
    /// coalesce is an interleaving, not a contract.
    send_then_raw: struct { data: []const u8, raw: []const u8 },
    /// Open the caller's gate, so a test waits until the peer has actually
    /// written instead of guessing when bytes arrive.
    signal: *Gate,
    /// Delay, to force the client to see a record boundary.
    pause_ms: u64,
    /// close_notify + socket close.
    close,
};

const ServerCtx = struct {
    fd: posix.fd_t,
    steps: []const Step,
    alpn: []const []const u8 = &.{},
    hybrid_groups: []const tls_core.kex.NamedGroup =
        tls_core.capabilities.recommended_server_groups,
    read_total: usize = 0,
    err: ?anyerror = null,
    done: Gate = .{},
    /// Share the worker scratch across sequential connections (#169).
    scratch: ?*tls.Server.Scratch = null,

    fn fail(ctx: *ServerCtx, err: anyerror) void {
        ctx.err = err;
    }
};

fn serverRun(ctx: *ServerCtx) void {
    defer ctx.done.open();
    const io = testIo();

    var key: tls_core.signature.PrivateKey = tls_core.signature.PrivateKey.fromP256Scalar(
        @ptrCast(test_scalar[0..32]),
    ) catch |err| {
        ctx.err = err;
        _ = std.c.close(ctx.fd);
        return;
    };
    defer key.deinit();

    var conn: tls.Server = undefined;
    var own_scratch: tls.Server.Scratch = .init;
    const scratch = ctx.scratch orelse &own_scratch;
    conn.accept(io, streamFor(ctx.fd), .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
        .alpn = ctx.alpn,
        .hybrid_groups = ctx.hybrid_groups,
    }, scratch) catch |err| {
        ctx.err = err;
        return;
    };
    defer conn.deinit();

    const r = conn.reader();
    const w = conn.writer();

    for (ctx.steps) |step| switch (step) {
        .send => |bytes| {
            w.writeAll(bytes) catch |err| return ctx.fail(err);
            w.flush() catch |err| return ctx.fail(err);
        },
        .expect_bytes => |n| {
            var buf: [4096]u8 = undefined;
            var got: usize = 0;
            while (got < n) {
                const want = @min(buf.len, n - got);
                const read = r.readSliceShort(buf[0..want]) catch |err| return ctx.fail(err);
                if (read == 0) return ctx.fail(error.UnexpectedEof);
                got += read;
            }
            ctx.read_total += got;
        },
        .drain => while (true) {
            r.fillMore() catch |err| switch (err) {
                error.EndOfStream => break,
                else => return ctx.fail(err),
            };
            const chunk = r.buffered();
            ctx.read_total += chunk.len;
            r.toss(chunk.len);
        },
        .send_empty_records => |count| for (0..count) |_| {
            const record = conn.hs.sendApplicationData("", &conn.out.data) catch |err|
                return ctx.fail(err);
            const written = std.c.write(ctx.fd, record.ptr, record.len);
            conn.hs.completeWrite();
            if (written != @as(isize, @intCast(record.len))) return ctx.fail(error.ShortWrite);
        },
        .send_key_update => |request| {
            const record = conn.hs.sendKeyUpdate(&conn.out.data, request) catch |err|
                return ctx.fail(err);
            const written = std.c.write(ctx.fd, record.ptr, record.len);
            conn.hs.completeWrite();
            if (written != @as(isize, @intCast(record.len))) return ctx.fail(error.ShortWrite);
        },
        .send_fragmented_key_update => switch (conn.hs) {
            .established => |*c| {
                const ku = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x00 };
                var wire_buf: [128]u8 = undefined;
                const first = c.session.tx.encrypt(.handshake, ku[0..2], &wire_buf) catch |err|
                    return ctx.fail(err);
                const w1 = std.c.write(ctx.fd, first.ptr, first.len);
                if (w1 != @as(isize, @intCast(first.len))) return ctx.fail(error.ShortWrite);
                const second = c.session.tx.encrypt(.handshake, ku[2..], &wire_buf) catch |err|
                    return ctx.fail(err);
                const w2 = std.c.write(ctx.fd, second.ptr, second.len);
                if (w2 != @as(isize, @intCast(second.len))) return ctx.fail(error.ShortWrite);
                c.session.ratchetTx(.update_not_requested) catch |err| return ctx.fail(err);
            },
            .handshaking => return ctx.fail(error.NotEstablished),
        },
        .send_corrupt_record => {
            const record = conn.hs.sendApplicationData("tamper", &conn.out.data) catch |err|
                return ctx.fail(err);
            // Flip a bit in the ciphertext body, past the 5-byte record header.
            const mutable = @constCast(record);
            mutable[frame.header_len] ^= 0x01;
            const written = std.c.write(ctx.fd, mutable.ptr, mutable.len);
            conn.hs.completeWrite();
            if (written != @as(isize, @intCast(mutable.len))) return ctx.fail(error.ShortWrite);
        },
        .send_corrupt_then => |data| {
            var out: [256]u8 = undefined;
            const corrupt = conn.hs.sendApplicationData("tamper", &conn.out.data) catch |err|
                return ctx.fail(err);
            if (corrupt.len > out.len) return ctx.fail(error.BufferTooSmall);
            @memcpy(out[0..corrupt.len], corrupt);
            out[frame.header_len] ^= 0x01;
            conn.hs.completeWrite();
            const valid = conn.hs.sendApplicationData(data, &conn.out.data) catch |err|
                return ctx.fail(err);
            const total = corrupt.len + valid.len;
            if (total > out.len) return ctx.fail(error.BufferTooSmall);
            @memcpy(out[corrupt.len..total], valid);
            conn.hs.completeWrite();
            const written = std.c.write(ctx.fd, &out, total);
            if (written != @as(isize, @intCast(total))) return ctx.fail(error.ShortWrite);
        },
        .expect_peer_alert => |expected| {
            r.fillMore() catch |err| switch (err) {
                error.ReadFailed => {},
                else => return ctx.fail(err),
            };
            const read_err = conn.readError() orelse return ctx.fail(error.ExpectedAlert);
            if (read_err != error.TlsAlertReceived) return ctx.fail(error.UnexpectedReadError);
            const peer_alert: ?tls_core.alert.Alert = switch (conn.hs) {
                .handshaking => |hs| hs.lastPeerAlert(),
                .established => |*c| c.session.lastPeerAlert(),
            };
            const got = peer_alert orelse return ctx.fail(error.ExpectedAlert);
            if (got.description != expected) return ctx.fail(error.WrongAlert);
        },
        .set_rx_seq => |seq| switch (conn.hs) {
            .handshaking => |hs| hs.rx.seq = seq,
            .established => |*c| c.session.rx.seq = seq,
        },
        .send_fatal_alert => |description| {
            const record = conn.hs.sendAlert(description, &conn.out.data) catch |err|
                return ctx.fail(err);
            const written = std.c.write(ctx.fd, record.ptr, record.len);
            conn.hs.completeWrite();
            if (written != @as(isize, @intCast(record.len))) return ctx.fail(error.ShortWrite);
        },
        .send_raw => |bytes| {
            var rest = bytes;
            while (rest.len > 0) {
                const written = std.c.write(ctx.fd, rest.ptr, rest.len);
                if (written <= 0) return ctx.fail(error.WriteFailed);
                rest = rest[@intCast(written)..];
            }
        },
        .send_then_raw => |pair| {
            const record = conn.hs.sendApplicationData(pair.data, &conn.out.data) catch |err|
                return ctx.fail(err);
            var buf: [4096]u8 = undefined;
            const total = record.len + pair.raw.len;
            if (total > buf.len) return ctx.fail(error.BufferTooSmall);
            @memcpy(buf[0..record.len], record);
            @memcpy(buf[record.len..][0..pair.raw.len], pair.raw);
            const written = std.c.write(ctx.fd, &buf, total);
            conn.hs.completeWrite();
            if (written != @as(isize, @intCast(total))) return ctx.fail(error.ShortWrite);
        },
        .signal => |gate| gate.open(),
        .pause_ms => |ms| sleepMs(ms),
        .close => conn.close(),
    };
}

/// A peer that speaks no TLS at all: it writes one blob and then holds the
/// socket open until the test releases it.
///
/// A record-layer failure has to be reached while the peer is still
/// connected. A peer that closed would make "rejected the header" and "waited
/// for a body that never came, then saw EOF" produce the same error, so the
/// difference would be invisible. The wait is bounded and the timeout is
/// recorded, which turns a blocked handshake into a failure with a reason
/// rather than a hung suite.
const RawPeer = struct {
    fd: posix.fd_t,
    bytes: []const u8,
    written: Gate = .{},
    release: Gate = .{},
    failed: ?anyerror = null,
    timed_out: bool = false,

    fn run(peer: *RawPeer) void {
        defer _ = std.c.close(peer.fd);
        var rest = peer.bytes;
        while (rest.len > 0) {
            const written = std.c.write(peer.fd, rest.ptr, rest.len);
            if (written <= 0) {
                peer.failed = error.WriteFailed;
                return;
            }
            rest = rest[@intCast(written)..];
        }
        peer.written.open();
        peer.release.wait() catch {
            peer.timed_out = true;
        };
    }
};

fn spawnServer(ctx: *ServerCtx) !std.Thread {
    return std.Thread.spawn(.{}, serverRun, .{ctx});
}

// ───────────────────────────────
// Client-authenticated server thread
// ───────────────────────────────

/// Servers with client-identity retention storage: enough for the fixture
/// leaf (420 bytes DER), and deliberately too small for it.
const IdentityServer = tls.ServerWith(.{ .client_identity_storage = 1024 });
const TinyIdentityServer = tls.ServerWith(.{ .client_identity_storage = 8 });

/// Thread context for client-authentication cases. `identity` and
/// `identity_zeroed` mirror server-side state for main-thread assertions
/// after `join`.
const AuthServerCtx = struct {
    fd: posix.fd_t,
    client_auth: tls.ClientAuth,
    steps: []const Step,
    /// Copy of the retained client leaf DER (`info().client_identity` points
    /// into Stream storage that teardown zeroes, so a borrowed slice cannot
    /// cross the join). Empty means no identity was retained.
    identity_buf: [1024]u8 = undefined,
    identity_len: usize = 0,
    client_fingerprint: ?tls_core.certificate.Fingerprint = null,
    /// Set after teardown: the wrapper zeroed its identity storage.
    identity_zeroed: bool = false,
    err: ?anyerror = null,

    fn fail(ctx: *AuthServerCtx, err: anyerror) void {
        ctx.err = err;
    }

    fn identity(ctx: *const AuthServerCtx) ?[]const u8 {
        return if (ctx.identity_len == 0) null else ctx.identity_buf[0..ctx.identity_len];
    }
};

/// A client presenting the fixture credentials (or none) to a server with a
/// `client_auth` policy. RFC 8446 §4.4.2, §4.4.3.
fn clientCredentials() !tls_core.signature.PrivateKey {
    return tls_core.signature.PrivateKey.fromP256Scalar(@ptrCast(client_scalar[0..32]));
}

fn authServerRun(comptime Server: type) fn (*AuthServerCtx) void {
    return struct {
        fn run(ctx: *AuthServerCtx) void {
            authServerExchange(Server, ctx) catch |err| {
                ctx.err = err;
            };
        }
    }.run;
}

fn authServerExchange(comptime Server: type, ctx: *AuthServerCtx) !void {
    const io = testIo();
    var key: tls_core.signature.PrivateKey = tls_core.signature.PrivateKey.fromP256Scalar(
        @ptrCast(test_scalar[0..32]),
    ) catch |err| {
        ctx.err = err;
        _ = std.c.close(ctx.fd);
        return;
    };
    defer key.deinit();

    var conn: Server = undefined;
    var scratch: tls.Server.Scratch = .init;
    conn.accept(io, streamFor(ctx.fd), .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
        .client_auth = ctx.client_auth,
    }, &scratch) catch |err| {
        ctx.err = err;
        return;
    };
    defer {
        conn.deinit();
        ctx.identity_zeroed = mem.allEqual(u8, &conn.client_identity_storage.data, 0);
    }
    if (conn.info().client_identity) |der| {
        assert(der.len <= ctx.identity_buf.len);
        @memcpy(ctx.identity_buf[0..der.len], der);
        ctx.identity_len = der.len;
    }
    ctx.client_fingerprint = conn.info().client_fingerprint;

    const r = conn.reader();
    const w = conn.writer();
    for (ctx.steps) |step| switch (step) {
        .send => |bytes| {
            w.writeAll(bytes) catch |err| return ctx.fail(err);
            w.flush() catch |err| return ctx.fail(err);
        },
        .expect_bytes => |n| {
            var buf: [4096]u8 = undefined;
            var got: usize = 0;
            while (got < n) {
                const want = @min(buf.len, n - got);
                const read = r.readSliceShort(buf[0..want]) catch |err| return ctx.fail(err);
                if (read == 0) return ctx.fail(error.UnexpectedEof);
                got += read;
            }
        },
        .drain => while (true) {
            r.fillMore() catch |err| switch (err) {
                error.EndOfStream => break,
                else => return ctx.fail(err),
            };
            r.toss(r.bufferedLen());
        },
        .close => conn.close(),
        else => return ctx.fail(error.UnsupportedStep),
    };
}

// ───────────────────────────────
// Split-half test gates
// ───────────────────────────────

const Gate = struct {
    const State = enum(u8) { closed, open };
    state: std.atomic.Value(State) = .init(.closed),

    fn open(gate: *Gate) void {
        gate.state.store(.open, .release);
    }

    fn isOpen(gate: *const Gate) bool {
        return gate.state.load(.acquire) == .open;
    }

    fn wait(gate: *const Gate) !void {
        for (0..1_000_000) |_| {
            if (gate.isOpen()) return;
            std.Thread.yield() catch return error.TestGateFailed;
        }
        return error.TestGateTimedOut;
    }
};

// These masks intentionally mirror the private state word. They let tests wait
// for exact operation boundaries without sleeps or scheduler guesses.
const state_tx_update_pending: u16 = 1 << 4;
const state_tx_poisoned: u16 = 1 << 5;
const state_rx_busy: u16 = 1 << 6;
const state_tx_busy: u16 = 1 << 7;
const state_failed: u16 = 1 << 8;

const TearWriteState = enum { idle, armed, fail };
threadlocal var tear_write_state: TearWriteState = .idle;

const AbortWriteHarness = struct {
    const State = enum(u8) { idle, armed, blocked };
    const Shutdown = enum(u8) { none, recv, send, both };
    state: std.atomic.Value(State) = .init(.idle),
    shutdown: std.atomic.Value(Shutdown) = .init(.none),
    entered: Gate = .{},
    aborted: Gate = .{},
};
var abort_write_harness: *AbortWriteHarness = undefined;

fn tearingNetWrite(
    userdata: ?*anyopaque,
    handle: net.Socket.Handle,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
) net.Stream.Writer.Error!usize {
    switch (tear_write_state) {
        .idle => return testIo().vtable.netWrite(userdata, handle, header, data, splat),
        .armed => {
            assert(header.len == 0);
            assert(data.len == 1);
            assert(splat == 1);
            assert(data[0].len > 7);
            tear_write_state = .fail;
            return 7;
        },
        .fail => {
            tear_write_state = .idle;
            return error.SocketUnconnected;
        },
    }
}

fn blockingNetWrite(
    userdata: ?*anyopaque,
    handle: net.Socket.Handle,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
) net.Stream.Writer.Error!usize {
    if (abort_write_harness.state.cmpxchgStrong(
        .armed,
        .blocked,
        .acq_rel,
        .acquire,
    ) == null) {
        abort_write_harness.entered.open();
        abort_write_harness.aborted.wait() catch return error.Canceled;
        return error.SocketUnconnected;
    }
    return testIo().vtable.netWrite(userdata, handle, header, data, splat);
}

fn blockingNetShutdown(
    userdata: ?*anyopaque,
    handle: net.Socket.Handle,
    how: net.ShutdownHow,
) net.ShutdownError!void {
    abort_write_harness.shutdown.store(switch (how) {
        .recv => .recv,
        .send => .send,
        .both => .both,
    }, .release);
    abort_write_harness.aborted.open();
    return testIo().vtable.netShutdown(userdata, handle, how);
}

/// 0.17 form of `tearingNetWrite`: intercept the net_write operation.
fn tearingOperate(
    _: ?*anyopaque,
    operation: Io.Operation,
) Io.Cancelable!Io.Operation.Result {
    switch (operation) {
        .net_write => |write| {
            switch (tear_write_state) {
                .idle => {},
                .armed => {
                    assert(write.header.len == 0);
                    assert(write.data.len == 1);
                    assert(write.splat == 1);
                    assert(write.data[0].len > 7);
                    tear_write_state = .fail;
                    return .{ .net_write = 7 };
                },
                .fail => {
                    tear_write_state = .idle;
                    return .{ .net_write = error.SocketUnconnected };
                },
            }
        },
        else => {},
    }
    return testIo().operate(operation);
}

/// 0.17 form of `blockingNetWrite`: hold the net_write until abort wakes it.
fn blockingOperate(
    _: ?*anyopaque,
    operation: Io.Operation,
) Io.Cancelable!Io.Operation.Result {
    switch (operation) {
        .net_write => {
            if (abort_write_harness.state.cmpxchgStrong(
                .armed,
                .blocked,
                .acq_rel,
                .acquire,
            ) == null) {
                abort_write_harness.entered.open();
                abort_write_harness.aborted.wait() catch return error.Canceled;
                return .{ .net_write = error.SocketUnconnected };
            }
        },
        else => {},
    }
    return testIo().operate(operation);
}

fn waitState(conn: *const tls.Client, mask: u16) !void {
    for (0..1_000_000) |_| {
        if (conn.state.load(.acquire) & mask != 0) return;
        std.Thread.yield() catch return error.TestGateFailed;
    }
    return error.TestGateTimedOut;
}

const ClientReadCtx = struct {
    conn: *tls.Client,
    data: [16]u8 = undefined,
    len: usize = 0,
    err: ?anyerror = null,
    done: Gate = .{},
};

fn clientReadRun(ctx: *ClientReadCtx) void {
    defer ctx.done.open();
    ctx.len = ctx.conn.reader().readSliceShort(&ctx.data) catch |err| {
        ctx.err = if (err == error.ReadFailed)
            ctx.conn.readError() orelse err
        else
            err;
        return;
    };
}

const ClientWriteCtx = struct {
    conn: *tls.Client,
    data: []const u8,
    err: ?anyerror = null,
    done: Gate = .{},
};

fn clientWriteRun(ctx: *ClientWriteCtx) void {
    defer ctx.done.open();
    const w = ctx.conn.writer();
    w.writeAll(ctx.data) catch |err| {
        ctx.err = if (err == error.WriteFailed)
            ctx.conn.writeError() orelse err
        else
            err;
        return;
    };
    w.flush() catch |err| {
        ctx.err = if (err == error.WriteFailed)
            ctx.conn.writeError() orelse err
        else
            err;
    };
}

const KeyUpdateExpectation = enum { application_data, close_notify };
const KeyUpdateSource = enum { peer_request, published_request };

const KeyUpdateServerCtx = struct {
    fd: posix.fd_t,
    expectation: KeyUpdateExpectation = .application_data,
    source: KeyUpdateSource = .peer_request,
    ready: Gate = .{},
    release: Gate = .{},
    done: Gate = .{},
    err: ?anyerror = null,
};

fn keyUpdateServerRun(ctx: *KeyUpdateServerCtx) void {
    defer ctx.done.open();
    keyUpdateServerExchange(ctx) catch |err| {
        ctx.err = err;
    };
}

fn keyUpdateServerExchange(ctx: *KeyUpdateServerCtx) !void {
    const io = testIo();
    var key: tls_core.signature.PrivateKey = try .fromP256Scalar(
        @ptrCast(test_scalar[0..32]),
    );
    defer key.deinit();

    var conn: tls.Server = undefined;
    var scratch: tls.Server.Scratch = .init;
    try conn.accept(io, streamFor(ctx.fd), .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
    }, &scratch);
    defer conn.deinit();

    ctx.ready.open();
    try ctx.release.wait();

    // RFC 8446 §4.6.3 — request a reciprocal key update. The client must
    // answer before its next application-data record.
    if (ctx.source == .peer_request) {
        const update = try conn.hs.sendKeyUpdate(
            &conn.out.data,
            .update_requested,
        );
        const written = std.c.write(ctx.fd, update.ptr, update.len);
        if (written != @as(isize, @intCast(update.len))) return error.ShortWrite;
        conn.hs.completeWrite();
    }

    var storage: [tls_core.RecordBuffer.recommended_storage]u8 = undefined;
    var rb: tls_core.RecordBuffer = .init(&storage);
    var stage: enum { response, application, done } = .response;
    while (stage != .done) {
        while (try rb.next()) |record| {
            const event = try conn.hs.receiveRecord(record);
            switch (event) {
                .key_update => |request| {
                    if (stage != .response or request != .update_not_requested)
                        return error.BadKeyUpdateOrder;
                    stage = .application;
                },
                .application_data => |data| {
                    if (ctx.expectation != .application_data or
                        stage != .application or
                        !mem.eql(u8, data, "payload"))
                    {
                        return error.BadApplicationOrder;
                    }
                    stage = .done;
                },
                .none => {},
                // Tickets are server-issued (RFC 8446 §4.6.1).
                .new_session_ticket => return error.UnexpectedServerEvent,
                .closed => {
                    if (ctx.expectation != .close_notify or stage != .application)
                        return error.UnexpectedEof;
                    stage = .done;
                },
            }
            if (stage == .done) break;
        }
        if (stage == .done) break;
        const n = try posix.read(ctx.fd, rb.writable());
        if (n == 0) return error.UnexpectedEof;
        rb.advance(n);
    }

    if (ctx.expectation == .application_data) {
        const w = conn.writer();
        try w.writeAll("go");
        try w.flush();
    }
    conn.close();
}

const ClientCloseCtx = struct {
    conn: *tls.Client,
    started: Gate = .{},
    done: Gate = .{},
    err: ?tls.WriteError = null,
};

fn clientCloseRun(ctx: *ClientCloseCtx) void {
    defer ctx.done.open();
    ctx.started.open();
    ctx.conn.closeWrite();
    ctx.err = ctx.conn.writeError();
}

const buffered_key_update_payload = "buffered-keyupdate-payload-0123456789";

const BufferedKeyUpdateServerCtx = struct {
    fd: posix.fd_t,
    ready: Gate = .{},
    release: Gate = .{},
    response_seen: Gate = .{},
    done: Gate = .{},
    err: ?anyerror = null,
};

fn bufferedKeyUpdateServerRun(ctx: *BufferedKeyUpdateServerCtx) void {
    defer ctx.done.open();
    bufferedKeyUpdateServerExchange(ctx) catch |err| {
        ctx.err = err;
    };
}

fn bufferedKeyUpdateServerExchange(ctx: *BufferedKeyUpdateServerCtx) !void {
    const io = testIo();
    var key: tls_core.signature.PrivateKey = try .fromP256Scalar(
        @ptrCast(test_scalar[0..32]),
    );
    defer key.deinit();

    var conn: tls.Server = undefined;
    var scratch: tls.Server.Scratch = .init;
    try conn.accept(io, streamFor(ctx.fd), .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
    }, &scratch);
    defer conn.deinit();

    ctx.ready.open();
    try ctx.release.wait();

    const update = try conn.hs.sendKeyUpdate(&conn.out.data, .update_requested);
    const written = std.c.write(ctx.fd, update.ptr, update.len);
    if (written != @as(isize, @intCast(update.len))) return error.ShortWrite;
    conn.hs.completeWrite();

    var storage: [tls_core.RecordBuffer.recommended_storage]u8 = undefined;
    var rb: tls_core.RecordBuffer = .init(&storage);
    var stage: enum { response, application, done } = .response;
    while (stage != .done) {
        while (try rb.next()) |record| {
            const event = try conn.hs.receiveRecord(record);
            switch (event) {
                .key_update => |request| {
                    if (stage != .response or request != .update_not_requested)
                        return error.BadKeyUpdateOrder;
                    stage = .application;
                    ctx.response_seen.open();
                },
                .application_data => |data| {
                    if (stage != .application or
                        !mem.eql(u8, data, buffered_key_update_payload))
                    {
                        return error.BadApplicationOrder;
                    }
                    stage = .done;
                },
                .none => {},
                // Tickets are server-issued (RFC 8446 §4.6.1).
                .new_session_ticket => return error.UnexpectedServerEvent,
                .closed => return error.UnexpectedEof,
            }
            if (stage == .done) break;
        }
        if (stage == .done) break;
        const n = try posix.read(ctx.fd, rb.writable());
        if (n == 0) return error.UnexpectedEof;
        rb.advance(n);
    }

    const w = conn.writer();
    try w.writeAll("ok");
    try w.flush();
    conn.close();
}

const small_record_limit: u16 = 512;
const small_max_plaintext: usize = @as(usize, small_record_limit) - 1;
const small_request_len: usize = small_max_plaintext * 2 + 137;
const small_response_len: usize = small_max_plaintext + 99;

fn smallRequestByte(index: usize) u8 {
    return @truncate(index *% 37 +% 11);
}

fn smallResponseByte(index: usize) u8 {
    return @truncate(index *% 53 +% 29);
}

const RecordLimitServerCtx = struct {
    fd: posix.fd_t,
    ready: Gate = .{},
    done: Gate = .{},
    writer_buffer_len: usize = 0,
    err: ?anyerror = null,
};

fn recordLimitServerRun(ctx: *RecordLimitServerCtx) void {
    defer ctx.done.open();
    recordLimitServerExchange(ctx) catch |err| {
        ctx.err = err;
    };
}

fn recordLimitServerExchange(ctx: *RecordLimitServerCtx) !void {
    const io = testIo();
    var key: tls_core.signature.PrivateKey = try .fromP256Scalar(
        @ptrCast(test_scalar[0..32]),
    );
    defer key.deinit();

    var conn: tls.Server = undefined;
    var scratch: tls.Server.Scratch = .init;
    try conn.accept(io, streamFor(ctx.fd), .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
        .record_size_limit = small_record_limit,
    }, &scratch);
    defer conn.deinit();

    ctx.writer_buffer_len = conn.writer().buffer.len;
    ctx.ready.open();

    var request: [small_request_len]u8 = undefined;
    try conn.reader().readSliceAll(&request);
    for (request, 0..) |byte, i| {
        if (byte != smallRequestByte(i)) return error.RequestCorrupted;
    }

    var response: [small_response_len]u8 = undefined;
    for (&response, 0..) |*byte, i| byte.* = smallResponseByte(i);
    const w = conn.writer();
    try w.writeAll(response[0 .. small_max_plaintext / 2]);
    try w.writeAll(response[small_max_plaintext / 2 ..]);
    try w.flush();
    conn.close();
}

const rebase_server_ack = "ok";

const RebaseServerCtx = struct {
    fd: posix.fd_t,
    ready: Gate = .{},
    done: Gate = .{},
    received_len: usize = 0,
    corrupt_at: ?usize = null,
    err: ?anyerror = null,
};

fn rebaseServerRun(ctx: *RebaseServerCtx) void {
    defer ctx.done.open();
    rebaseServerExchange(ctx) catch |err| {
        ctx.err = err;
    };
}

fn rebaseServerExchange(ctx: *RebaseServerCtx) !void {
    const io = testIo();
    var key: tls_core.signature.PrivateKey = try .fromP256Scalar(
        @ptrCast(test_scalar[0..32]),
    );
    defer key.deinit();

    var conn: tls.Server = undefined;
    var scratch: tls.Server.Scratch = .init;
    try conn.accept(io, streamFor(ctx.fd), .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
        .record_size_limit = small_record_limit,
    }, &scratch);
    defer conn.deinit();

    ctx.ready.open();

    var received: [small_request_len]u8 = undefined;
    try conn.reader().readSliceAll(&received);
    ctx.received_len = received.len;
    for (received, 0..) |byte, i| {
        if (byte != smallRequestByte(i)) {
            ctx.corrupt_at = i;
            break;
        }
    }

    // Acknowledge even a corrupted request so the client can finish cleanly
    // and inspect `corrupt_at` rather than failing on the transport read.
    const w = conn.writer();
    try w.writeAll(rebase_server_ack);
    try w.flush();
    conn.close();
}

const RebaseWriteMode = enum { byte, slice };

fn writeRebasedRequest(
    w: *Io.Writer,
    request: []const u8,
    preserve: usize,
    mode: RebaseWriteMode,
) Io.Writer.Error!void {
    switch (mode) {
        .byte => for (request) |byte| try w.writeBytePreserve(preserve, byte),
        .slice => {
            var rest = request;
            while (rest.len > 0) {
                const chunk_len = @min(rest.len, 100);
                const dest = try w.writableSlicePreserve(preserve, chunk_len);
                @memcpy(dest, rest[0..chunk_len]);
                rest = rest[chunk_len..];
            }
        },
    }
}

// ───────────────────────────────
// Tests
// ───────────────────────────────

// RFC 8446 — full TLS 1.3 handshake, application data both directions, ALPN,
// and clean close_notify over a socketpair.
test "post-handshake reassembly storage config completes a handshake" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{ .{ .expect_bytes = 0 }, .close } };
    const server = try spawnServer(&sctx);

    var conn: ReassemblingClient = undefined;
    var scratch: ReassemblingClient.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();
    const info = conn.info();
    try testing.expect(info.group == .x25519_mlkem768 or info.group == .x25519 or
        info.group == .secp256r1 or info.group == .secp384r1);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

test "post-handshake reassembly storage: fragmented KeyUpdate via tls_std" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .send_fragmented_key_update, .{ .send = "ok" }, .close },
    };
    const server = try spawnServer(&sctx);

    var conn: ReassemblingClient = undefined;
    var scratch: ReassemblingClient.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    var response: [2]u8 = undefined;
    try conn.reader().readSliceAll(&response);
    try testing.expectEqualStrings("ok", &response);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

test "round-trip: handshake, both directions, ALPN, close_notify" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .alpn = &.{"h2"},
        .steps = &.{ .{ .expect_bytes = 18 }, .{ .send = "hello" }, .close },
    };
    const server = try spawnServer(&sctx);

    var conn: IntrospectingClient = undefined;
    var scratch: IntrospectingClient.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
        .alpn = &.{"h2"},
    }, &scratch);
    defer conn.deinit();

    try testing.expectEqualStrings("h2", conn.selectedAlpn().?);
    const info = conn.info();
    try testing.expectEqual(.aes_128_gcm_sha256, info.cipher_suite);
    // Both defaults are post-quantum, so this pair settles on the hybrid.
    if (tls_core.capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        try testing.expectEqual(.x25519_mlkem768, info.group)
    else
        try testing.expect(tls_core.capabilities.supportsGroup(.client, info.group));
    try testing.expectEqualStrings("h2", info.alpn.?);
    try testing.expectEqual(@as(usize, 1), info.peer_chain.len);
    try testing.expectEqualSlices(u8, test_cert_der, info.peer_chain[0]);

    const w = conn.writer();
    try w.writeAll("GET / HTTP/1.0\r\n\r\n");
    try w.flush();

    const r = conn.reader();
    var buf: [5]u8 = undefined;
    const n = try r.readSliceShort(&buf);
    try testing.expectEqualStrings("hello", buf[0..n]);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// RFC 8446 §5.2 — a blocked RX half does not own the TX sequence or output
// buffer. One writer can therefore send the record that unblocks its peer.
test "split halves: blocked read permits write progress" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .expect_bytes = 4 }, .{ .send = "pong" }, .close },
    };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    var read_ctx: ClientReadCtx = .{ .conn = &conn };
    const reader_thread: std.Thread = try .spawn(.{}, clientReadRun, .{&read_ctx});
    defer reader_thread.join();
    errdefer conn.abort();
    try waitState(&conn, state_rx_busy);

    var write_ctx: ClientWriteCtx = .{ .conn = &conn, .data = "ping" };
    const writer_thread: std.Thread = try .spawn(.{}, clientWriteRun, .{&write_ctx});
    defer writer_thread.join();
    errdefer conn.abort();

    try write_ctx.done.wait();
    try read_ctx.done.wait();
    try sctx.done.wait();
    if (write_ctx.err) |err| return err;
    if (read_ctx.err) |err| return err;
    if (sctx.err) |err| return err;
    try testing.expectEqualStrings("pong", read_ctx.data[0..read_ctx.len]);
    try testing.expectEqual(@as(usize, 4), sctx.read_total);

    conn.close();
}

// RFC 8446 §4.6.3 — after RX accepts update_requested, the reciprocal
// KeyUpdate precedes the next application record and both use correct epochs.
test "split halves: KeyUpdate response precedes concurrent application data" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: KeyUpdateServerCtx = .{ .fd = fds[1] };
    const server_thread: std.Thread = try .spawn(.{}, keyUpdateServerRun, .{&sctx});
    defer server_thread.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();
    try sctx.ready.wait();

    // Hold TX so the reader must publish the update request before either half
    // can write. This forces the ordering without sleeps.
    conn.tx_mutex.lockUncancelable(io);
    var lease_held = true;

    var read_ctx: ClientReadCtx = .{ .conn = &conn };
    const reader_thread: std.Thread = try .spawn(.{}, clientReadRun, .{&read_ctx});
    defer reader_thread.join();
    errdefer conn.abort();
    sctx.release.open();
    waitState(&conn, state_tx_update_pending) catch |err| {
        conn.tx_mutex.unlock(io);
        lease_held = false;
        conn.abort();
        return err;
    };

    var write_ctx: ClientWriteCtx = .{ .conn = &conn, .data = "payload" };
    const writer_thread = std.Thread.spawn(.{}, clientWriteRun, .{&write_ctx}) catch |err| {
        conn.tx_mutex.unlock(io);
        lease_held = false;
        conn.abort();
        return err;
    };
    defer writer_thread.join();
    defer if (lease_held) conn.tx_mutex.unlock(io);
    errdefer conn.abort();

    try waitState(&conn, state_tx_busy);
    conn.tx_mutex.unlock(io);
    lease_held = false;

    try write_ctx.done.wait();
    try read_ctx.done.wait();
    try sctx.done.wait();
    if (write_ctx.err) |err| return err;
    if (read_ctx.err) |err| return err;
    if (sctx.err) |err| return err;
    try testing.expectEqualStrings("go", read_ctx.data[0..read_ctx.len]);

    conn.close();
}

// RFC 8446 §4.6.3, W2 — the engine can record a peer KeyUpdate obligation
// before RX publishes `tx_update_pending`. A writer that reaches the engine in
// that window must answer the KeyUpdate and retry, not poison TX. Model the
// exact race state by setting the engine obligation with the atomic flag clear.
test "split halves: engine obligation before the RX flag answers and does not poison TX" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .expect_bytes = 7 }, .{ .send = "go" }, .close },
    };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    switch (conn.hs) {
        .established => |*c| c.session.key_update_obligation = .response_owed,
        .handshaking => return error.NotEstablished,
    }
    try testing.expectEqual(@as(u8, 0), conn.state.load(.acquire) & state_tx_update_pending);

    const w = conn.writer();
    try w.writeAll("payload");
    try w.flush();
    try testing.expectEqual(@as(?tls.WriteError, null), conn.writeError());

    try sctx.done.wait();
    if (sctx.err) |err| return err;
    try testing.expectEqual(@as(usize, 7), sctx.read_total);
    conn.close();
}

// RFC 8446 §4.6.3, §5.2 — a reader-side KeyUpdate response uses control_out,
// so it cannot clobber plaintext the Writer has staged in out[header_len..].
test "split halves: KeyUpdate response leaves buffered writer plaintext intact" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: BufferedKeyUpdateServerCtx = .{ .fd = fds[1] };
    const server_thread: std.Thread = try .spawn(
        .{},
        bufferedKeyUpdateServerRun,
        .{&sctx},
    );
    defer server_thread.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();
    try sctx.ready.wait();

    const w = conn.writer();
    try w.writeAll(buffered_key_update_payload);
    try testing.expectEqualStrings(buffered_key_update_payload, w.buffered());
    try testing.expectEqualStrings(
        buffered_key_update_payload,
        conn.out.data[frame.header_len .. frame.header_len + buffered_key_update_payload.len],
    );

    var read_ctx: ClientReadCtx = .{ .conn = &conn };
    const reader_thread: std.Thread = try .spawn(.{}, clientReadRun, .{&read_ctx});
    defer reader_thread.join();
    errdefer conn.abort();
    try waitState(&conn, state_rx_busy);
    sctx.release.open();

    try sctx.response_seen.wait();
    // The response went out through `control_out`; the staged plaintext in
    // `out` is untouched and still exactly what the Writer reports.
    try testing.expectEqualStrings(buffered_key_update_payload, w.buffered());
    try testing.expectEqualStrings(
        buffered_key_update_payload,
        conn.out.data[frame.header_len .. frame.header_len + buffered_key_update_payload.len],
    );

    try w.flush();
    try testing.expectEqual(@as(usize, 0), w.buffered().len);

    try read_ctx.done.wait();
    try sctx.done.wait();
    if (read_ctx.err) |err| return err;
    try testing.expectEqualStrings("ok", read_ctx.data[0..read_ctx.len]);
    if (sctx.err) |err| return err;
    conn.close();
}

// RFC 8449 §4, RFC 8446 §5.1 — a small negotiated record_size_limit caps the
// Writer's slice of `out`; buffered and direct writes split across records and
// round-trip byte-exact in both directions.
test "writer: small record_size_limit caps and preserves buffered writes" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: RecordLimitServerCtx = .{ .fd = fds[1] };
    const server_thread: std.Thread = try .spawn(.{}, recordLimitServerRun, .{&sctx});
    defer server_thread.join();

    // An oversized `write_buffer` adds no storage and is capped at the
    // negotiated outbound fragment once connected.
    const CappedClient = tls.ClientWith(.{
        .write_buffer = frame.max_plaintext_len * 2,
    });
    var conn: CappedClient = undefined;
    var scratch: CappedClient.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
        .record_size_limit = small_record_limit,
    }, &scratch);
    defer conn.deinit();
    try sctx.ready.wait();

    try testing.expectEqual(small_max_plaintext, conn.hs.maxOutboundPlaintext());
    try testing.expectEqual(conn.hs.maxOutboundPlaintext(), conn.writer().buffer.len);
    try testing.expectEqual(small_max_plaintext, sctx.writer_buffer_len);

    var request: [small_request_len]u8 = undefined;
    for (&request, 0..) |*byte, i| byte.* = smallRequestByte(i);
    const w = conn.writer();
    // Stage a partial buffer, then overflow it: drain encrypts the staged
    // plaintext in place before sending the remaining chunks.
    const buffered = small_max_plaintext / 2;
    try w.writeAll(request[0..buffered]);
    try testing.expectEqual(@as(usize, buffered), w.buffered().len);
    try w.writeAll(request[buffered..]);
    try w.flush();

    var response: [small_response_len]u8 = undefined;
    try conn.reader().readSliceAll(&response);
    for (response, 0..) |byte, i| {
        try testing.expectEqual(smallResponseByte(i), byte);
    }

    conn.close();
    try sctx.done.wait();
    if (sctx.err) |err| return err;
}

// RFC 8446 §5.2 — the Writer rebases by draining staged plaintext in place.
// Encryption writes the content-type byte and 16-byte tag immediately past
// the drained plaintext, where defaultRebase keeps the preserved tail. The
// preserved bytes must reach the peer intact for preserve below, at, and
// above the 17-byte trailer.
test "writer: rebase preserves staged plaintext across a record boundary" {
    const io = testIo();
    const cases = [_]struct { preserve: usize, mode: RebaseWriteMode }{
        .{ .preserve = 8, .mode = .byte },
        .{ .preserve = 17, .mode = .byte },
        .{ .preserve = 32, .mode = .byte },
        .{ .preserve = 8, .mode = .slice },
        .{ .preserve = 17, .mode = .slice },
        .{ .preserve = 32, .mode = .slice },
    };
    for (cases) |case| {
        const fds = try socketPair();
        defer _ = std.c.close(fds[0]);

        var sctx: RebaseServerCtx = .{ .fd = fds[1] };
        const server_thread: std.Thread = try .spawn(.{}, rebaseServerRun, .{&sctx});
        defer server_thread.join();

        var conn: tls.Client = undefined;
        var scratch: tls.Client.Scratch = .init;
        try conn.connect(io, streamFor(fds[0]), .{
            .host = test_host,
            .verify = .insecure,
            .record_size_limit = small_record_limit,
        }, &scratch);
        defer conn.deinit();
        try sctx.ready.wait();

        try testing.expectEqual(small_max_plaintext, conn.writer().buffer.len);

        var request: [small_request_len]u8 = undefined;
        for (&request, 0..) |*byte, i| byte.* = smallRequestByte(i);
        const w = conn.writer();
        try writeRebasedRequest(w, &request, case.preserve, case.mode);
        try w.flush();

        var ack: [rebase_server_ack.len]u8 = undefined;
        try conn.reader().readSliceAll(&ack);
        try testing.expectEqualStrings(rebase_server_ack, &ack);

        conn.close();
        try sctx.done.wait();
        try testing.expectEqual(@as(?usize, null), sctx.corrupt_at);
        try testing.expectEqual(small_request_len, sctx.received_len);
        if (sctx.err) |err| return err;
    }
}

// RFC 8446 §4.6.3 — every application-data boundary drains a KeyUpdate
// request that RX published before the writer acquired TX.
test "split halves: writer drains a published KeyUpdate request" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: KeyUpdateServerCtx = .{
        .fd = fds[1],
        .source = .published_request,
    };
    const server_thread: std.Thread = try .spawn(.{}, keyUpdateServerRun, .{&sctx});
    defer server_thread.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();
    try sctx.ready.wait();

    _ = conn.state.fetchOr(state_tx_update_pending, .release);
    sctx.release.open();
    const w = conn.writer();
    try w.writeAll("payload");
    try w.flush();

    try sctx.done.wait();
    if (sctx.err) |err| return err;
    conn.close();
}

// RFC 8446 §4.6.3, §6.1 — close_notify drains an already published KeyUpdate
// request before it closes TX.
test "split halves: closeWrite drains a published KeyUpdate request" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: KeyUpdateServerCtx = .{
        .fd = fds[1],
        .expectation = .close_notify,
        .source = .published_request,
    };
    const server_thread: std.Thread = try .spawn(.{}, keyUpdateServerRun, .{&sctx});
    defer server_thread.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();
    try sctx.ready.wait();

    _ = conn.state.fetchOr(state_tx_update_pending, .release);
    sctx.release.open();
    conn.closeWrite();

    try sctx.done.wait();
    if (sctx.err) |err| return err;
    conn.close();
}

// RFC 8446 §4.6.3, §6.1 — a pending KeyUpdate response precedes close_notify
// when the read half and close half compete for TX.
test "split halves: KeyUpdate response precedes concurrent close_notify" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: KeyUpdateServerCtx = .{
        .fd = fds[1],
        .expectation = .close_notify,
    };
    const server_thread: std.Thread = try .spawn(.{}, keyUpdateServerRun, .{&sctx});
    defer server_thread.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();
    try sctx.ready.wait();

    conn.tx_mutex.lockUncancelable(io);
    var lease_held = true;

    var read_ctx: ClientReadCtx = .{ .conn = &conn };
    const reader_thread: std.Thread = try .spawn(.{}, clientReadRun, .{&read_ctx});
    defer reader_thread.join();
    errdefer conn.abort();
    sctx.release.open();
    waitState(&conn, state_tx_update_pending) catch |err| {
        conn.tx_mutex.unlock(io);
        lease_held = false;
        conn.abort();
        return err;
    };

    var close_ctx: ClientCloseCtx = .{ .conn = &conn };
    const close_thread = std.Thread.spawn(.{}, clientCloseRun, .{&close_ctx}) catch |err| {
        conn.tx_mutex.unlock(io);
        lease_held = false;
        conn.abort();
        return err;
    };
    defer close_thread.join();
    defer if (lease_held) conn.tx_mutex.unlock(io);
    errdefer conn.abort();

    try close_ctx.started.wait();
    conn.tx_mutex.unlock(io);
    lease_held = false;

    try close_ctx.done.wait();
    try read_ctx.done.wait();
    try sctx.done.wait();
    if (close_ctx.err) |err| return err;
    if (read_ctx.err) |err| try testing.expectEqual(error.EndOfStream, err);
    try testing.expectEqual(@as(usize, 0), read_ctx.len);
    if (sctx.err) |err| return err;

    conn.close();
}

// RFC 8446 §5.3 — a failed transport write cannot release the record latch or
// reuse its sequence number. Later writes report TxPoisoned.
test "split halves: torn TX poisons later writes" {
    const base_io = testIo();
    var vtable = base_io.vtable.*;
    if (comptime direct_stream_io) {
        vtable.netWrite = tearingNetWrite;
    } else {
        vtable.operate = tearingOperate;
    }
    const io: Io = .{ .userdata = base_io.userdata, .vtable = &vtable };
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    const w = conn.writer();
    try w.writeAll("first");
    tear_write_state = .armed;
    try testing.expectError(error.WriteFailed, w.flush());
    try testing.expectEqual(error.SocketUnconnected, conn.writeError().?);
    try testing.expectEqual(TearWriteState.idle, tear_write_state);
    try testing.expect(conn.state.load(.acquire) & state_tx_poisoned != 0);
    try testing.expect(conn.hs.established.session.hasPendingWrite());
    // The staged plaintext was consumed before encryption, so `buffered()`
    // never exposes the ciphertext the failed record left in `out`.
    try testing.expectEqual(@as(usize, 0), w.buffered().len);

    // A later record drain still reports TxPoisoned, not a reused sequence.
    try w.writeAll("second");
    try testing.expectError(error.WriteFailed, w.flush());
    try testing.expectEqual(error.TxPoisoned, conn.writeError().?);

    conn.close();
    try sctx.done.wait();
    if (sctx.err) |err| return err;
}

// RFC 8446 §6.1 — abort wakes a blocked half but does not tear down its state.
// The owner joins that half before deinit clears the connection.
test "split halves: abort wakes blocked read before teardown" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    var read_ctx: ClientReadCtx = .{ .conn = &conn };
    {
        const reader_thread: std.Thread = try .spawn(.{}, clientReadRun, .{&read_ctx});
        defer reader_thread.join();
        errdefer conn.abort();
        try waitState(&conn, state_rx_busy);

        conn.abort();
        try read_ctx.done.wait();
        try testing.expectEqual(error.TlsAborted, read_ctx.err.?);
    }

    // Peer completion is not part of the abort contract. Close only after the
    // local half joins, then verify that the peer drains without error.
    conn.deinit();
    try sctx.done.wait();
    if (sctx.err) |err| return err;
}

// RFC 8446 §5.3, §6.1 — abort reaches the transport provider and wakes a
// writer after encryption but before transport progress.
test "split halves: abort wakes blocked write before teardown" {
    const base_io = testIo();
    var vtable = base_io.vtable.*;
    if (comptime direct_stream_io) {
        vtable.netWrite = blockingNetWrite;
        vtable.netShutdown = blockingNetShutdown;
    } else {
        vtable.operate = blockingOperate;
        // `netShutdown` is still a vtable hook on 0.17; abort reaches the
        // transport through it, which is what wakes the blocked write.
        vtable.netShutdown = blockingNetShutdown;
    }
    const io: Io = .{ .userdata = base_io.userdata, .vtable = &vtable };
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var harness: AbortWriteHarness = .{};
    abort_write_harness = &harness;

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    harness.state.store(.armed, .release);
    var write_ctx: ClientWriteCtx = .{ .conn = &conn, .data = "blocked" };
    {
        const writer_thread: std.Thread = try .spawn(.{}, clientWriteRun, .{&write_ctx});
        defer writer_thread.join();
        errdefer conn.abort();

        try harness.entered.wait();
        conn.abort();
        try testing.expect(harness.aborted.isOpen());
        try testing.expectEqual(
            AbortWriteHarness.Shutdown.both,
            harness.shutdown.load(.acquire),
        );
        try write_ctx.done.wait();
        try testing.expectEqual(error.TlsAborted, write_ctx.err.?);
        try testing.expect(conn.hs.established.session.hasPendingWrite());
        try testing.expect(conn.state.load(.acquire) & state_tx_poisoned != 0);
    }

    conn.deinit();
    try sctx.done.wait();
    if (sctx.err) |err| return err;
}

// `Config.peer_chain_storage` defaults to null, so the default Client does not
// retain the chain: `info().peer_chain` is empty and the struct is smaller.
test "info: peer_chain is empty without peer_chain_storage" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.close} };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    try testing.expectEqual(@as(usize, 0), conn.info().peer_chain.len);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// #81 — the core deliberately does not clear buffers it was lent, so whoever
// owns them must. Here that is the wrapper: `teardown` zeroes every buffer the
// Stream declares, including the retained chain and the record storage that
// held decrypted plaintext. Nothing else in the stack would.
test "deinit zeroes the wrapper's own buffers, including the retained chain" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{ .{ .send = "secret-payload" }, .drain } };
    const server = try spawnServer(&sctx);

    var conn: IntrospectingClient = undefined;
    var scratch: IntrospectingClient.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);

    const r = conn.reader();
    try r.fillMore();
    try testing.expectEqualStrings("secret-payload", r.buffered());
    r.toss(r.bufferedLen());

    // Before teardown: the DER is retained in the Stream's storage and the
    // plaintext is in its record and read buffers.
    try testing.expect(mem.find(u8, &conn.peer_chain_storage.data, test_cert_der) != null);
    try testing.expect(mem.find(u8, &conn.read_storage.data, "secret-payload") != null);

    // close_notify populates `control_out`, while handshake records remain in
    // `out`; teardown must wipe both.
    conn.closeWrite();
    try testing.expect(!mem.allEqual(u8, &conn.out.data, 0));
    try testing.expect(!mem.allEqual(u8, &conn.control_out, 0));

    conn.deinit();

    try testing.expect(mem.allEqual(u8, &conn.peer_chain_storage.data, 0));
    try testing.expect(mem.allEqual(u8, &conn.read_storage.data, 0));
    try testing.expect(mem.allEqual(u8, &conn.storage.data, 0));
    try testing.expect(mem.allEqual(u8, &conn.out.data, 0));
    try testing.expect(mem.allEqual(u8, &conn.control_out, 0));
    try testing.expect(mem.allEqual(u8, &scratch.reassembly.data, 0));

    server.join();
}

// A partially consumed record plus a `peek` past its end is the shape that
// breaks a reader whose buffer is the record itself: the stdlib rebases the
// leftover and asks for more, and the unconsumed tail must survive.
test "reader: peek past the current record keeps the unconsumed tail" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{
            .{ .send = "0123456789" },
            .{ .pause_ms = 50 },
            .{ .send = "ABCDEFGHIJ" },
            .drain,
        },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    try r.fillMore();
    try testing.expectEqual(@as(usize, 10), r.bufferedLen());
    r.toss(4);

    // Needs 8 bytes with only 6 buffered: crosses into the second record.
    try testing.expectEqualStrings("456789AB", try r.peek(8));
    // And the bytes before the peek are still gone, not resurrected.
    try testing.expectEqualStrings("456789ABCDEFGHIJ", try r.peek(16));

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// The line-oriented path an HTTP header parser uses. The delimiter lands in the
// second TLS record, so the reader must buffer across the record boundary.
test "reader: takeDelimiterInclusive spans a record boundary" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{
            .{ .send = "HTTP/1.1 200 OK\r\nContent-Len" },
            .{ .pause_ms = 50 },
            .{ .send = "gth: 5\r\n\r\nhello" },
            .drain,
        },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\n", try r.takeDelimiterInclusive('\n'));
    try testing.expectEqualStrings("Content-Length: 5\r\n", try r.takeDelimiterInclusive('\n'));
    try testing.expectEqualStrings("\r\n", try r.takeDelimiterInclusive('\n'));

    var body: [5]u8 = undefined;
    try r.readSliceAll(&body);
    try testing.expectEqualStrings("hello", &body);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// A line longer than the reader's look-ahead is a bounded, reported failure
// rather than an assert or silent truncation. `Config.read_buffer` is the knob.
test "reader: a line longer than read_buffer reports StreamTooLong" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    const line_len = frame.max_plaintext_len + 64;
    var sctx: ServerCtx = .{
        .fd = fds[1],
        // No newline anywhere in the first read_buffer bytes.
        .steps = &.{ .{ .send = &@as([line_len]u8, @splat('x')) }, .drain },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    try testing.expectError(error.StreamTooLong, r.takeDelimiterInclusive('\n'));

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// A short read leaves fewer than read_buffer bytes in the caller's first
// slice. The default readVec fills its own buffer and returns zero in that
// shape, even though the next decrypted record is sitting in that buffer.
test "reader: readVec fills a small remainder instead of returning zero with a record buffered" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{
            .{ .send = "GET" },
            .{ .pause_ms = 50 },
            .{ .send = " /" },
            .drain,
        },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    var request: [frame.max_plaintext_len]u8 = undefined;
    var first_vec: [1][]u8 = .{&request};
    const first = try r.readVec(&first_vec);
    try testing.expectEqual(@as(usize, 3), first);

    var rest_vec: [1][]u8 = .{request[first..]};
    const second = try r.readVec(&rest_vec);
    if (second == 0) {
        // This is the old failure, not EOF: both bytes are already buffered.
        try testing.expectEqualStrings(" /", r.buffered());
    }
    try testing.expectEqual(@as(usize, 2), second);
    try testing.expectEqualStrings("GET /", request[0 .. first + second]);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// One record can satisfy every caller slice. The read remains short at the
// record boundary rather than waiting for the destination's last spare byte.
test "reader: readVec splits a record across caller slices" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .send = "abcdef" }, .drain },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    var first: [2]u8 = undefined;
    var second: [1]u8 = undefined;
    var third: [4]u8 = undefined;
    var data: [3][]u8 = .{ &first, &second, &third };
    const n = try conn.reader().readVec(&data);
    try testing.expectEqual(@as(usize, 6), n);
    try testing.expectEqualStrings("ab", &first);
    try testing.expectEqualStrings("c", &second);
    try testing.expectEqualStrings("def", third[0..3]);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// A destination at least as large as the reader's free space already took the
// direct path through the default implementation. Its result stays unchanged.
test "reader: readVec preserves the ordinary direct read" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .send = "plain" }, .drain },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    var buf: [frame.max_plaintext_len]u8 = undefined;
    var data: [1][]u8 = .{&buf};
    const n = try conn.reader().readVec(&data);
    try testing.expectEqual(@as(usize, 5), n);
    try testing.expectEqualStrings("plain", buf[0..n]);
    try testing.expectEqual(@as(usize, 0), conn.reader().bufferedLen());

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// Streaming straight to another writer moves record bytes to the sink without
// an intermediate copy through the reader's buffer.
test "reader: stream to a writer drains the connection" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .send = "abc" }, .{ .send = "def" }, .close },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer = .fixed(&sink_buf);
    _ = try conn.reader().streamRemaining(&sink);
    try testing.expectEqualStrings("abcdef", sink.buffered());

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// RFC 8446 §6.1 — close_notify is a write-side half-close; the peer's
// application data stays readable until its own close_notify arrives.
test "closeWrite: preserves the peer's response" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .expect_bytes = 4 }, .{ .send = "ok" }, .close },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const w = conn.writer();
    try w.writeAll("ping");
    try w.flush();
    conn.closeWrite();

    const r = conn.reader();
    try r.fillMore();
    try testing.expectEqualStrings("ok", r.buffered());
    r.toss(2);
    try testing.expectError(error.EndOfStream, r.fillMore());

    server.join();
    if (sctx.err) |err| return err;
}

// RFC 8446 §4.6.3, §6.1 — a KeyUpdate request after our close_notify does not
// require a response when no later application record can be sent.
test "closeWrite: reads through a later KeyUpdate request" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{
            .drain,
            .{ .send_key_update = .update_requested },
            .{ .send = "after" },
            .close,
        },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();
    conn.closeWrite();

    const r = conn.reader();
    var response: [5]u8 = undefined;
    try r.readSliceAll(&response);
    try testing.expectEqualStrings("after", &response);
    try testing.expectError(error.EndOfStream, r.fillMore());

    server.join();
    if (sctx.err) |err| return err;
}

// Staged plaintext the caller already handed to the Writer must reach the peer
// before close_notify, not get zeroed with the rest of the buffers.
test "close: flushes staged plaintext before close_notify" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    // Note the missing flush: close() owes the caller this write.
    try conn.writer().writeAll("unflushed");
    conn.close();

    server.join();
    if (sctx.err) |err| return err;
    try testing.expectEqual(@as(usize, "unflushed".len), sctx.read_total);
}

// RFC 8446 §5.1 — plaintext beyond max_plaintext_len splits across records.
test "writer: a large write spans multiple records" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    const payload_len = frame.max_plaintext_len * 2 + 137;
    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .expect_bytes = payload_len }, .{ .send = "done" }, .close },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    var payload: [payload_len]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @intCast(i & 0xff);
    const w = conn.writer();
    try w.writeAll(&payload);
    try w.flush();

    const r = conn.reader();
    var buf: [4]u8 = undefined;
    try r.readSliceAll(&buf);
    try testing.expectEqualStrings("done", &buf);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
    try testing.expectEqual(payload_len, sctx.read_total);
}

// A write after the write side is closed fails instead of silently dropping.
test "writer: rejects writes after closeWrite" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    conn.closeWrite();
    const w = conn.writer();
    // Enough to overflow the staging buffer so drain runs during writeAll.
    const big = @as([(frame.max_plaintext_len + 1)]u8, @splat('x'));
    try testing.expectError(error.WriteFailed, w.writeAll(&big));
    try testing.expectEqual(tls.WriteError.TlsClosed, conn.writeError().?);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// `accept` with no credentials fails before touching the network, and the
// failure path still leaves the Stream teardown-safe (no undefined `deinit`).
test "accept: empty cert_chain fails and cleans up after itself" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var key: tls_core.signature.PrivateKey = try .fromP256Scalar(@ptrCast(test_scalar[0..32]));
    defer key.deinit();

    var conn: tls.Server = undefined;
    var scratch: tls.Server.Scratch = .init;
    try testing.expectError(error.MissingCredentials, conn.accept(io, streamFor(fds[1]), .{
        .cert_chain = &.{},
        .signer = key.signer(),
    }, &scratch));
    // Documented as harmless after a failed accept.
    conn.deinit();
}

// #88 — `connect`/`accept` can fail before in-place init (local keygen), and
// that path cannot be forced without a backend-fault seam, so the pre-init
// cleanup is pinned directly through `abortBeforeInit`: the owned socket is
// closed (the peer sees EOF) and the closed sentinel keeps a later `deinit`
// the documented no-op.
test "abortBeforeInit: peer sees EOF and deinit stays a no-op" {
    const io = testIo();
    // Nonblocking on purpose: if the owned end is ever left open, the read
    // below must fail with EAGAIN, not block the suite forever.
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.socketpair(
        posix.AF.UNIX,
        posix.SOCK.STREAM,
        0,
        &fds,
    ));
    defer _ = std.c.close(fds[0]);

    // Darwin does not accept SOCK_NONBLOCK in socketpair's type argument.
    const flags = std.c.fcntl(fds[0], posix.F.GETFL);
    try testing.expect(flags >= 0);
    const nonblock: posix.O = .{ .NONBLOCK = true };
    try testing.expectEqual(@as(c_int, 0), std.c.fcntl(
        fds[0],
        posix.F.SETFL,
        flags | @as(c_int, @bitCast(nonblock)),
    ));

    var client: tls.Client = undefined;
    client.abortBeforeInit(io, streamFor(fds[1]));

    // Owned end closed: the peer reads EOF, not a leaked fd.
    var buf: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try posix.read(fds[0], &buf));

    // The documented failure contract: later abort and deinit calls are
    // harmless and idempotent.
    client.abort();
    client.deinit();
    client.deinit();
}

// A hostname the fixture certificate does not cover must fail verification even
// with chain anchoring disabled, and the client must not report it as a generic
// protocol error.
// #173 — the refusal names the cause, so a CLI can print what to fix.
test "connect: a hostname mismatch surfaces as CertificateHostMismatch" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try testing.expectError(
        error.CertificateHostMismatch,
        conn.connect(io, streamFor(fds[0]), .{
            .host = "wrong.example.com",
            .verify = .insecure,
        }, &scratch),
    );
    conn.deinit();

    server.join();
    // The server sees the client's bad_certificate alert (RFC 8446 §6.2) as a
    // fatal peer alert rather than a truncated connection.
    try testing.expectEqual(@as(?anyerror, error.TlsAlertReceived), sctx.err);
}

// ALPN with no overlap: the server refuses, the client learns why from the
// server's no_application_protocol alert. RFC 7301 §3.2.
test "alpn: no overlap fails both sides with a reason" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .alpn = &.{"h2"}, .steps = &.{.drain} };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    const result = conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
        .alpn = &.{"spdy/1"},
    }, &scratch);
    try testing.expectError(error.TlsAlertReceived, result);
    conn.deinit();

    server.join();
    try testing.expectEqual(@as(?anyerror, error.NoApplicationProtocol), sctx.err);
}

// `Io.Reader` can only carry `error.ReadFailed`, which on its own cannot tell a
// cancelled task from a forged record from a dead socket. `readError()` recovers
// the cause, matching the `std.Io.net.Stream.Reader.err` convention.
test "readError: a forged record is reported as TlsDecryptError" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{ .send_corrupt_record, .drain } };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.TlsDecryptError, conn.readError().?);

    conn.deinit();
    server.join();
}

// RFC 8446 §6.2 — a peer abort is a distinct outcome from a broken transport,
// and a caller that wants to log a reason needs to see which.
test "readError: a peer fatal alert is reported as TlsAlertReceived" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .send_fatal_alert = .internal_error }, .drain },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.TlsAlertReceived, conn.readError().?);

    // A peer fatal alert is a latched TLS read failure: later reads and
    // writes refuse instead of continuing on a dead connection.
    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.TlsAlertReceived, conn.readError().?);
    const w = conn.writer();
    try w.writeAll("blocked");
    try testing.expectError(error.WriteFailed, w.flush());
    try testing.expectEqual(error.TlsProtocolError, conn.writeError().?);

    conn.deinit();
    server.join();
}

// RFC 8446 §5.2, §6.2 — a record that fails authentication is fatal: the
// reader latches the failure, the mapped bad_record_mac alert goes out, a
// buffered valid record is not delivered on retry, and writes refuse.
test "reader: fatal record error latches, alerts bad_record_mac, and refuses later I/O" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{
            .{ .send_corrupt_then = "after" },
            .{ .expect_peer_alert = .bad_record_mac },
            .close,
        },
    };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.TlsDecryptError, conn.readError().?);
    try testing.expect(conn.state.load(.acquire) & state_failed != 0);

    // The valid record behind the bad one must not be returned on retry.
    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.TlsDecryptError, conn.readError().?);

    const w = conn.writer();
    try w.writeAll("blocked");
    try testing.expectError(error.WriteFailed, w.flush());
    try testing.expectEqual(error.TlsProtocolError, conn.writeError().?);

    conn.close();
    try sctx.done.wait();
    if (sctx.err) |err| return err;
}

// The cause is null until something actually fails, so a caller cannot mistake a
// stale value for a fresh failure on a healthy connection.
test "readError: null on a healthy connection" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{ .{ .send = "fine" }, .close } };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    try r.fillMore();
    try testing.expectEqualStrings("fine", r.buffered());
    try testing.expectEqual(@as(?tls.ReadError, null), conn.readError());
    try testing.expectEqual(@as(?tls.WriteError, null), conn.writeError());

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// RFC 8446 §5.1 allows zero-length application_data fragments and rate-limits
// them nowhere, so a peer could otherwise keep a read call from ever returning.
// The refill gives up instead of spinning forever.
test "reader: a flood of empty records is bounded, not an infinite read" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .send_empty_records = 200 }, .drain },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    // Not EndOfStream (the peer is still there) and not a hang.
    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.IdleRecordFlood, conn.readError().?);

    conn.deinit();
    server.join();
}

// A moderate number of empty records is legal padding and must not fail: the
// bound exists to stop a flood, not to reject the countermeasure.
test "reader: a few empty records are skipped, then real data arrives" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .send_empty_records = 8 }, .{ .send = "payload" }, .close },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    var buf: [7]u8 = undefined;
    try r.readSliceAll(&buf);
    try testing.expectEqualStrings("payload", &buf);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// RFC 8446 §5.5 — the writer sends KeyUpdate(update_not_requested) at the TX
// usage-limit threshold before the next application record, and that record
// is accepted under the new epoch.
test "writer: automatic KeyUpdate before the AEAD usage limit" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    const limit = tls_core.aead.keyUsageLimit(.aes_128_gcm_sha256);
    var steps = [_]Step{
        .{ .set_rx_seq = limit - 1 },
        .{ .expect_bytes = 4 },
        .close,
    };
    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &steps };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    switch (conn.hs) {
        .established => |*c| c.session.tx.seq = limit - 1,
        .handshaking => return error.NotEstablished,
    }

    const w = conn.writer();
    try w.writeAll("ping");
    try w.flush();

    try sctx.done.wait();
    if (sctx.err) |err| return err;
    try testing.expectEqual(@as(usize, 4), sctx.read_total);
    switch (conn.hs) {
        .established => |*c| try testing.expectEqual(@as(u64, 1), c.session.tx.seq),
        .handshaking => return error.NotEstablished,
    }
    conn.close();
}

// hasBuffered lets a readiness loop drain records that arrived in one transport
// read without blocking on the next one.
test "hasBuffered: drains coalesced records without a transport read" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{ .{ .send = "one" }, .{ .send = "two" }, .{ .send = "three" }, .close },
    };
    const server = try spawnServer(&sctx);

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(testing.allocator);

    // One blocking read, then drain whatever else it delivered.
    try r.fillMore();
    while (true) {
        const chunk = r.buffered();
        try seen.appendSlice(testing.allocator, chunk);
        r.toss(chunk.len);
        if (!conn.hasBuffered()) break;
        r.fillMore() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    try testing.expectStringStartsWith(seen.items, "one");

    // hasBuffered does not promise that the peer finished its writes. Drain
    // the remaining payload before closing, or its next send can hit EPIPE.
    const expected = "onetwothree";
    try testing.expect(seen.items.len <= expected.len);
    var remaining: [expected.len]u8 = undefined;
    const rest = remaining[0 .. expected.len - seen.items.len];
    try r.readSliceAll(rest);
    try seen.appendSlice(testing.allocator, rest);
    try testing.expectEqualStrings(expected, seen.items);

    conn.close();
    server.join();
    if (sctx.err) |err| return err;
}

// RFC 8446 §5.1 — the record content types are handshake, alert,
// application_data, and change_cipher_spec. A header naming anything else
// fails on the five header bytes alone; the body its length field claims
// never has to arrive. `hasBuffered` is what lets a poll loop reach that
// error instead of reading again for a body it does not need, and it has to
// answer yes for a broken header as well as for a complete record.
//
// The peer sends the record and the broken header in one `write`, under the
// smallest MSS, so one segment carries both and one read delivers both. Two
// writes would be two segments, and whether a read happens to coalesce them
// is an interleaving, not a contract: the first version of this test passed
// on Linux loopback and failed on macOS for exactly that reason.
test "hasBuffered: a bad header behind a good record is buffered, and the read fails" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var written: Gate = .{};
    var sctx: ServerCtx = .{
        .fd = fds[1],
        .steps = &.{
            .{ .send_then_raw = .{ .data = "hello", .raw = "GET /" } },
            .{ .signal = &written },
            // Held open so a read that waits for the body blocks here and
            // reports EOF at close, not the protocol error the header earns.
            .{ .pause_ms = 150 },
            .close,
        },
    };
    const server = try spawnServer(&sctx);
    defer server.join();

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{ .host = test_host, .verify = .insecure }, &scratch);
    defer conn.deinit();

    // Wait for the peer's single write, so the read below cannot lose a race
    // with it and observe a half-delivered segment.
    try written.wait();

    const r = conn.reader();
    try r.fillMore();
    const chunk = r.buffered();
    try testing.expectEqualStrings("hello", chunk);
    r.toss(chunk.len);

    // No transport read between the two: the bad header arrived in the same
    // read as the record, so a drain loop must still see work to do.
    try testing.expect(conn.hasBuffered());
    try testing.expectError(error.ReadFailed, r.fillMore());
    try testing.expectEqual(tls.ReadError.TlsProtocolError, conn.readError().?);
}

// RFC 8446 §5.1 — a peer that sends `GET /` and nothing else has sent a
// header whose content type is not a record type. The handshake must fail on
// that header rather than wait for the body its length field claims. `GET /`
// is a 5-byte header by accident of length; the content type read as 'G' is
// the reason it fails.
test "connect: a header-only failure ends the handshake without waiting for a body" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var peer: RawPeer = .{ .fd = fds[1], .bytes = "GET /" };
    const thread: std.Thread = try .spawn(.{}, RawPeer.run, .{&peer});

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    const result = conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    // Released whatever happened, so a blocked handshake gets EOF from the
    // peer and the test reports it instead of hanging.
    peer.release.open();
    thread.join();

    try testing.expect(!peer.timed_out);
    try testing.expectEqual(@as(?anyerror, null), peer.failed);
    try testing.expectError(error.HandshakeProtocolError, result);
}

test "accept: a header-only failure ends the handshake without waiting for a body" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var peer: RawPeer = .{ .fd = fds[1], .bytes = "GET /" };
    const thread: std.Thread = try .spawn(.{}, RawPeer.run, .{&peer});

    var key: tls_core.signature.PrivateKey = try .fromP256Scalar(@ptrCast(test_scalar[0..32]));
    defer key.deinit();

    var conn: tls.Server = undefined;
    var scratch: tls.Server.Scratch = .init;
    const result = conn.accept(io, streamFor(fds[0]), .{
        .cert_chain = &.{test_cert_der},
        .signer = key.signer(),
    }, &scratch);
    peer.release.open();
    thread.join();

    try testing.expect(!peer.timed_out);
    try testing.expectEqual(@as(?anyerror, null), peer.failed);
    try testing.expectError(error.HandshakeProtocolError, result);
}

// ───────────────────────────────
// Client authentication (mTLS)
// ───────────────────────────────

// RFC 8446 §4.4.2, §4.4.3, §4.4.4 — required client auth over a socketpair:
// the client presents the fixture chain, the server verifies it (insecure
// anchoring: the self-signed fixture is its own root) and retains the exact
// leaf DER, and application data flows both directions. The wrapper zeroes
// its identity storage on teardown (#81: the core never clears lent buffers).
test "client auth: required insecure mTLS retains the exact client leaf DER" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: AuthServerCtx = .{
        .fd = fds[1],
        .client_auth = .{ .required = .insecure },
        .steps = &.{ .{ .expect_bytes = 4 }, .{ .send = "pong" }, .close },
    };
    const server: std.Thread = try .spawn(.{}, authServerRun(IdentityServer), .{&sctx});

    var client_key = try clientCredentials();
    defer client_key.deinit();
    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
        .client_credentials = .{
            .cert_chain = &.{client_cert_der},
            .signer = client_key.signer(),
        },
    }, &scratch);
    defer conn.deinit();

    // A client Stream never carries a client identity, credentials or not.
    try testing.expectEqual(@as(?[]const u8, null), conn.info().client_identity);

    const w = conn.writer();
    try w.writeAll("ping");
    try w.flush();
    const r = conn.reader();
    var buf: [4]u8 = undefined;
    try r.readSliceAll(&buf);
    try testing.expectEqualStrings("pong", &buf);
    conn.close();

    server.join();
    if (sctx.err) |err| return err;
    // The retained identity is the exact fixture DER, byte for byte.
    try testing.expectEqualSlices(u8, client_cert_der, sctx.identity().?);
    // And teardown zeroed the wrapper-owned storage that held it.
    try testing.expect(sctx.identity_zeroed);
}

// RFC 8446 §4.4.2-§4.4.4 — self-signed fingerprint policy needs no CA bundle
// or insecure override, and both identities survive compact-session extraction.
test "client auth: self-signed fingerprint identities survive extraction" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: AuthServerCtx = .{
        .fd = fds[1],
        .client_auth = .{ .required = .leaf_fingerprint },
        .steps = &.{ .{ .expect_bytes = 4 }, .{ .send = "pong" }, .close },
    };
    const server: std.Thread = try .spawn(.{}, authServerRun(IdentityServer), .{&sctx});

    var client_key = try clientCredentials();
    defer client_key.deinit();
    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .leaf_fingerprint,
        .client_credentials = .{
            .cert_chain = &.{client_cert_der},
            .signer = client_key.signer(),
        },
    }, &scratch);
    defer conn.deinit();

    var expected_server: tls_core.certificate.Fingerprint = undefined;
    std.crypto.hash.sha2.Sha256.hash(test_cert_der, &expected_server, .{});
    try testing.expectEqual(expected_server, conn.info().peer_fingerprint.?);

    const w = conn.writer();
    try w.writeAll("ping");
    try w.flush();
    const r = conn.reader();
    var buf: [4]u8 = undefined;
    try r.readSliceAll(&buf);
    try testing.expectEqualStrings("pong", &buf);
    conn.close();

    server.join();
    if (sctx.err) |err| return err;
    var expected_client: tls_core.certificate.Fingerprint = undefined;
    std.crypto.hash.sha2.Sha256.hash(client_cert_der, &expected_client, .{});
    try testing.expectEqual(expected_client, sctx.client_fingerprint.?);
    try testing.expectEqualSlices(u8, client_cert_der, sctx.identity().?);
}

// RFC 8446 §4.4.2 — optional client auth accepts an empty client
// Certificate: the handshake completes and no identity is retained.
test "client auth: optional with no client certificate succeeds, identity null" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: AuthServerCtx = .{
        .fd = fds[1],
        .client_auth = .{ .optional = .insecure },
        .steps = &.{ .{ .send = "ok" }, .close },
    };
    const server: std.Thread = try .spawn(.{}, authServerRun(IdentityServer), .{&sctx});

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    const r = conn.reader();
    var buf: [2]u8 = undefined;
    try r.readSliceAll(&buf);
    try testing.expectEqualStrings("ok", &buf);
    conn.close();

    server.join();
    if (sctx.err) |err| return err;
    try testing.expectEqual(@as(?[]const u8, null), sctx.identity());
}

// RFC 8446 §4.4.2 — required client auth with no client certificate is a
// rejection on the server and a certificate_required alert on the client.
test "client auth: required with no client certificate is rejected" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: AuthServerCtx = .{
        .fd = fds[1],
        .client_auth = .{ .required = .insecure },
        .steps = &.{.drain},
    };
    const server: std.Thread = try .spawn(.{}, authServerRun(IdentityServer), .{&sctx});

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    // The client's Finished is already on the wire when the server verifies
    // the (missing) certificate, so connect cannot carry the verdict: the
    // rejection surfaces on the read path. RFC 8446 §4.4.2, §4.4.4. The
    // server's post-Finished alert uses application traffic keys, so the
    // client receives a peer alert rather than reporting an AEAD failure.
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.TlsAlertReceived, conn.readError().?);

    server.join();
    try testing.expectEqual(@as(?anyerror, error.ClientCertificateRejected), sctx.err);
}

// An empty credential chain is unusable caller configuration: rejected as
// InvalidOptions before any wire I/O, so the peer sees a bare EOF (the owned
// socket is closed by the failure path), and a later deinit stays a no-op.
test "client credentials: empty chain is InvalidOptions before wire I/O" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);

    var client_key = try clientCredentials();
    defer client_key.deinit();
    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    try testing.expectError(error.InvalidOptions, conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
        .client_credentials = .{ .cert_chain = &.{}, .signer = client_key.signer() },
    }, &scratch));
    conn.deinit();

    server.join();
    // The server thread observed EOF (a truncated handshake), not a hang.
    try testing.expectEqual(@as(?anyerror, error.HandshakeProtocolError), sctx.err);
}

// RFC 8446 §4.4.2 — a verified client leaf that cannot fit
// `Config.client_identity_storage` is a sizing fault, not a rejected
// certificate: the server reports HandshakeBufferTooShort and the client sees
// the resulting fatal alert.
test "client auth: undersized identity storage surfaces HandshakeBufferTooShort" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: AuthServerCtx = .{
        .fd = fds[1],
        .client_auth = .{ .required = .insecure },
        .steps = &.{.drain},
    };
    const server: std.Thread = try .spawn(.{}, authServerRun(TinyIdentityServer), .{&sctx});

    var client_key = try clientCredentials();
    defer client_key.deinit();
    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    // Same verdict timing as the no-certificate case: the client's flight was
    // already sent, so the fatal alert lands on the read path.
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
        .client_credentials = .{
            .cert_chain = &.{client_cert_der},
            .signer = client_key.signer(),
        },
    }, &scratch);
    defer conn.deinit();

    try testing.expectError(error.ReadFailed, conn.reader().fillMore());
    try testing.expectEqual(tls.ReadError.TlsAlertReceived, conn.readError().?);

    server.join();
    try testing.expectEqual(@as(?anyerror, error.HandshakeBufferTooShort), sctx.err);
    try testing.expectEqual(@as(?[]const u8, null), sctx.identity());
}

// ───────────────────────────────
// Trust anchors
// ───────────────────────────────

/// PEM-wrap one DER certificate the way a store file carries it: 64-column
/// body, markers on their own lines (RFC 7468 §2).
fn writePem(writer: *Io.Writer, der_bytes: []const u8) !void {
    try writer.writeAll("-----BEGIN CERTIFICATE-----\n");
    var encoded_buf: [4096]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&encoded_buf, der_bytes);
    var rest = encoded;
    while (rest.len > 64) {
        try writer.writeAll(rest[0..64]);
        try writer.writeByte('\n');
        rest = rest[64..];
    }
    try writer.writeAll(rest);
    try writer.writeAll("\n-----END CERTIFICATE-----\n");
}

fn pemOf(out: []u8, der_bytes: []const u8) ![]const u8 {
    var writer: Io.Writer = .fixed(out);
    try writePem(&writer, der_bytes);
    return writer.buffered();
}

// RFC 7468 §2, RFC 5280 §4.1 — a root read from a PEM file anchors a chain, so
// `.system_bundle` and a caller-supplied store agree on what an anchor is.
test "trust store: a PEM file of roots loads" {
    const io = testIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var pem_buf: [8192]u8 = undefined;
    const pem = try pemOf(&pem_buf, &fixtures.key_capacity_root_der);
    try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data = pem });

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try tls.trust_store.addCertsFromFile(
        &bundle,
        testing.allocator,
        io,
        tmp.dir,
        "ca.pem",
        fixtures.key_capacity_time,
    );
    try testing.expectEqual(@as(usize, 1), bundle.map.count());
}

// #177: the exact repro. It is well-formed DER, so a check on the outer TLV
// alone passes it, and std's unchecked walk then indexes past the end. The
// load must be an error.
test "trust store: a truncated certificate is a load error, not a crash" {
    const io = testIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var pem_buf: [128]u8 = undefined;
    const pem = try pemOf(&pem_buf, &.{ 0x30, 0x03, 0x02, 0x01, 0x01 });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.pem", .data = pem });

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try testing.expectError(error.InvalidCertificateDer, tls.trust_store.addCertsFromFile(
        &bundle,
        testing.allocator,
        io,
        tmp.dir,
        "broken.pem",
        fixtures.key_capacity_time,
    ));
    try testing.expectEqual(@as(usize, 0), bundle.bytes.items.len);
}

// A directory can hold files that are not certificates. Adding nothing is the
// answer; failing the whole store would make one stray README fatal.
test "trust store: a file with no certificate markers adds nothing" {
    const io = testIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "README", .data = "not a trust store\n" });

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try tls.trust_store.addCertsFromFile(
        &bundle,
        testing.allocator,
        io,
        tmp.dir,
        "README",
        fixtures.key_capacity_time,
    );
    try testing.expectEqual(@as(usize, 0), bundle.map.count());
}

// Audit L1 — a well-formed unsupported root is skipped by the shared decoder,
// so it no longer aborts loading the rest of the trust store.
test "trust store: an unsupported certificate does not abort the file" {
    const io = testIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var good_buf: [8192]u8 = undefined;
    var bad_buf: [8192]u8 = undefined;
    var combined: [16384]u8 = undefined;
    const good = try pemOf(&good_buf, &fixtures.key_capacity_root_der);
    const bad = try pemOf(&bad_buf, &fixtures.extension_critical_der);
    @memcpy(combined[0..good.len], good);
    @memcpy(combined[good.len..][0..bad.len], bad);
    try tmp.dir.writeFile(io, .{
        .sub_path = "mixed.pem",
        .data = combined[0 .. good.len + bad.len],
    });

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try tls.trust_store.addCertsFromFile(
        &bundle,
        testing.allocator,
        io,
        tmp.dir,
        "mixed.pem",
        fixtures.key_capacity_time,
    );
    try testing.expectEqual(@as(usize, 1), bundle.map.count());
}

// Audit W5/L5 — a FIFO (and a symlink to one) in a trust directory must not
// block readFileAlloc; a symlink to a regular file still loads.
test "trust store: FIFO and symlink-to-FIFO add nothing without blocking" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var pem_buf: [8192]u8 = undefined;
    const pem = try pemOf(&pem_buf, &fixtures.key_capacity_root_der);
    try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data = pem });
    try tmp.dir.symLink(io, "ca.pem", "good-link.pem", .{});

    var fifo_path_buf: [256]u8 = undefined;
    const fifo_path = try mem.print(
        &fifo_path_buf,
        ".zig-cache/tmp/{s}/fifo.pem",
        .{tmp.sub_path[0..]},
    );
    const fifo_z = try posix.toPosixPath(fifo_path);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&fifo_z, 0o600));
    try tmp.dir.symLink(io, "fifo.pem", "fifo-link.pem", .{});

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try tls.trust_store.addCertsFromFile(
        &bundle,
        testing.allocator,
        io,
        tmp.dir,
        "fifo.pem",
        fixtures.key_capacity_time,
    );
    try tls.trust_store.addCertsFromFile(
        &bundle,
        testing.allocator,
        io,
        tmp.dir,
        "fifo-link.pem",
        fixtures.key_capacity_time,
    );
    try testing.expectEqual(@as(usize, 0), bundle.map.count());
    try tls.trust_store.addCertsFromFile(
        &bundle,
        testing.allocator,
        io,
        tmp.dir,
        "good-link.pem",
        fixtures.key_capacity_time,
    );
    try testing.expectEqual(@as(usize, 1), bundle.map.count());
}

// A BEGIN with no END is a truncated file, which is a load error rather than a
// silently shorter store.
test "trust store: an unterminated PEM block is an error" {
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try testing.expectError(error.MissingEndCertificateMarker, tls.trust_store.addCertsFromPemBytes(
        &bundle,
        testing.allocator,
        "-----BEGIN CERTIFICATE-----\nMIIB\n",
        fixtures.key_capacity_time,
    ));
}

// #172 — a client can print who it connected to. The chain is already
// verified by the handshake; this only decodes it for display, and every byte
// of the text came from the peer.
test "peer identity: a verified chain decodes to a subject and SANs" {
    const io = testIo();
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);

    var conn: IntrospectingClient = undefined;
    var scratch: IntrospectingClient.Scratch = .init;
    try conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
    }, &scratch);
    defer conn.deinit();

    const chain = conn.info().peer_chain;
    try testing.expect(chain.len >= 1);
    const leaf = try tls_core.Certificate.parse(.{ .buffer = chain[0], .index = 0 });

    var subject: [128]u8 = undefined;
    var subject_len: usize = 0;
    var attributes = leaf.subjectAttributes();
    while (try attributes.next()) |entry| {
        if ((entry.attribute orelse continue) != .commonName) continue;
        var writer: Io.Writer = .fixed(subject[subject_len..]);
        try entry.value.write(&writer);
        subject_len += writer.buffered().len;
    }
    try testing.expectEqualStrings(test_host, subject[0..subject_len]);

    var sans: [128]u8 = undefined;
    var sans_len: usize = 0;
    var names = try leaf.subjectAltNames();
    while (try names.next()) |name| {
        if (name.kind != .dNSName) continue;
        if (sans_len != 0) {
            @memcpy(sans[sans_len..][0..1], ",");
            sans_len += 1;
        }
        @memcpy(sans[sans_len..][0..name.value.len], name.value);
        sans_len += name.value.len;
    }
    try testing.expectEqualStrings(test_host, sans[0..sans_len]);

    // The validity window is already decoded; only its rendering is the
    // caller's business.
    try testing.expect(leaf.validity.not_after > leaf.validity.not_before);

    conn.close();
    server.join();
}

// #169 — one scratch serves connection after connection. `accept` initializes
// the engine on entry and consumes it on exit, so a worker's accept loop reuses
// one scratch for every connection it ever handshakes.
test "scratch: one worker scratch serves sequential handshakes" {
    const io = testIo();
    var scratch: tls.Server.Scratch = .init;

    for (0..2) |_| {
        const fds = try socketPair();
        var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain}, .scratch = &scratch };
        const server = try spawnServer(&sctx);

        var conn: tls.Client = undefined;
        var client_scratch: tls.Client.Scratch = .init;
        try conn.connect(io, streamFor(fds[0]), .{
            .host = test_host,
            .verify = .insecure,
        }, &client_scratch);
        defer conn.deinit();
        defer _ = std.c.close(fds[0]);

        // A completed handshake, not just an initialized engine: the second
        // round is the proof that the scratch survived an extraction.
        try testing.expectEqual(tls_core.CipherSuite.aes_128_gcm_sha256, conn.info().cipher_suite);

        conn.close();
        server.join();
        try testing.expectEqual(@as(?anyerror, null), sctx.err);
    }
}

// #271 — two client connections with retained peer chains share one worker
// Client.Scratch. The first stays open while the second handshakes over the
// same scratch; its inline chain storage, ALPN, and traffic remain intact.
test "scratch: a second client handshake leaves the first connection intact" {
    const io = testIo();
    var scratch: tls.Client.Scratch = .init;

    const fds1 = try socketPair();
    defer _ = std.c.close(fds1[0]);
    var sctx1: ServerCtx = .{
        .fd = fds1[1],
        .alpn = &.{"h2"},
        .steps = &.{ .{ .expect_bytes = 4 }, .{ .send = "pong" }, .close },
    };
    const server1 = try spawnServer(&sctx1);

    var conn1: IntrospectingClient = undefined;
    try conn1.connect(io, streamFor(fds1[0]), .{
        .host = test_host,
        .verify = .insecure,
        .alpn = &.{"h2"},
    }, &scratch);
    defer conn1.deinit();
    try testing.expectEqualStrings("h2", conn1.selectedAlpn().?);
    const chain1 = conn1.info().peer_chain;
    try testing.expectEqual(@as(usize, 1), chain1.len);
    try testing.expectEqualSlices(u8, test_cert_der, chain1[0]);

    // Handshake a second connection over the same scratch while conn1 stays
    // open. It negotiates a different ALPN so a stale or shared selection
    // cannot pass by coincidence.
    const fds2 = try socketPair();
    defer _ = std.c.close(fds2[0]);
    var sctx2: ServerCtx = .{
        .fd = fds2[1],
        .alpn = &.{"http/1.1"},
        .steps = &.{.drain},
    };
    const server2 = try spawnServer(&sctx2);

    var conn2: IntrospectingClient = undefined;
    try conn2.connect(io, streamFor(fds2[0]), .{
        .host = test_host,
        .verify = .insecure,
        .alpn = &.{"http/1.1"},
    }, &scratch);
    defer conn2.deinit();
    try testing.expectEqualStrings("http/1.1", conn2.selectedAlpn().?);
    try testing.expectEqual(@as(usize, 1), conn2.info().peer_chain.len);

    // conn1 still reports the same retained chain storage and ALPN, and it can
    // still exchange application data in both directions.
    const info1 = conn1.info();
    try testing.expectEqualStrings("h2", conn1.selectedAlpn().?);
    try testing.expectEqualStrings("h2", info1.alpn.?);
    try testing.expectEqual(@as(usize, 1), info1.peer_chain.len);
    try testing.expectEqualSlices(u8, test_cert_der, info1.peer_chain[0]);
    try testing.expectEqual(@intFromPtr(chain1[0].ptr), @intFromPtr(info1.peer_chain[0].ptr));
    const w = conn1.writer();
    try w.writeAll("ping");
    try w.flush();
    const r = conn1.reader();
    var buf: [4]u8 = undefined;
    try r.readSliceAll(&buf);
    try testing.expectEqualStrings("pong", &buf);

    conn2.close();
    server2.join();
    if (sctx2.err) |err| return err;

    conn1.close();
    server1.join();
    if (sctx1.err) |err| return err;
}

// RFC 8446 §5.1 — one handshake message may span several records. The server's
// ClientHello reassembly buffer lives in the worker scratch now (#169), so this
// pins that `accept` really lends it: without the lend, a fragmented
// ClientHello fails with HandshakeBufferTooShort.
test "scratch: the reassembly buffer reassembles a split ClientHello" {
    const fds = try socketPair();
    defer _ = std.c.close(fds[0]);

    var sctx: ServerCtx = .{ .fd = fds[1], .steps = &.{.drain} };
    const server = try spawnServer(&sctx);

    var keypairs: tls_core.ClientHandshake.KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var hs: tls_core.ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = test_host,
        .now_sec = 0,
        .random = .{ .data = @splat(0x11) },
    });
    defer hs.deinit();

    // One ClientHello handshake message, framed by the core into one record.
    var out: [8192]u8 = undefined;
    const record = try hs.start(&out);
    const hello = record[frame.header_len..];

    // Send it as two records, splitting the handshake message in half, which
    // is legal fragmentation and leaves the server to put it back together.
    const split = hello.len / 2;
    var rec_a: [8192]u8 = undefined;
    var rec_b: [8192]u8 = undefined;
    @memcpy(rec_a[frame.header_len..][0..split], hello[0..split]);
    @memcpy(rec_b[frame.header_len..][0 .. hello.len - split], hello[split..]);
    frame.Header.init(.handshake, @intCast(split)).write(rec_a[0..frame.header_len]);
    frame.Header.init(.handshake, @intCast(hello.len - split)).write(rec_b[0..frame.header_len]);

    try writeFully(fds[0], rec_a[0 .. frame.header_len + split]);
    try writeFully(fds[0], rec_b[0 .. frame.header_len + hello.len - split]);

    // Reassembly worked if the server moved on to its own flight. A server that
    // could not put the ClientHello back together answers with an alert or
    // nothing at all, so the ServerHello is the proof.
    var reply: [4096]u8 = undefined;
    const n = try readSome(fds[0], &reply);
    _ = std.c.close(fds[0]);
    try testing.expect(n > frame.header_len);
    // frame.ContentType.handshake. Written out because a 0.17 `zig fmt` rewrites
    // `@intFromEnum` into a builtin 0.16 cannot parse.
    try testing.expectEqual(@as(u8, 0x16), reply[0]);
    try testing.expectEqual(@as(u8, 0x02), reply[frame.header_len]); // ServerHello

    server.join();
}

fn readSome(fd: posix.fd_t, out: []u8) !usize {
    const n = std.c.read(fd, out.ptr, out.len);
    if (n <= 0) return error.ReadFailed;
    return @intCast(n);
}

fn writeFully(fd: posix.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteZero;
        rest = rest[@intCast(n)..];
    }
}

const CaptureClientHelloCtx = struct {
    fd: posix.fd_t,
    storage: tls_core.RecordBuffer.Storage = .empty,
    record_len: usize = 0,
    err: ?anyerror = null,
};

fn captureClientHelloRun(ctx: *CaptureClientHelloCtx) void {
    defer _ = std.c.close(ctx.fd);
    var rb: tls_core.RecordBuffer = .init(&ctx.storage.buffer);
    while (true) {
        const maybe_record = rb.next() catch |err| {
            ctx.err = err;
            return;
        };
        if (maybe_record) |record| {
            ctx.record_len = record.len;
            return;
        }
        const n = readSome(ctx.fd, rb.writable()) catch |err| {
            ctx.err = err;
            return;
        };
        rb.advance(n);
    }
}

// RFC 8446 §4.2.7, §4.2.8 — ClientOptions.validate checks advertised_groups
// and key_share_groups before any socket work.
test "option preflight validates advertised_groups and key_share_groups" {
    const empty_advertised: tls.Client.Options = .{
        .host = test_host,
        .verify = .insecure,
        .advertised_groups = &.{},
    };
    try testing.expectError(error.EmptyAdvertisedGroups, empty_advertised.validate());

    const empty_shares: tls.Client.Options = .{
        .host = test_host,
        .verify = .insecure,
        .key_share_groups = &.{},
    };
    try testing.expectError(error.EmptyKeyShareGroups, empty_shares.validate());

    const share_not_advertised: tls.Client.Options = .{
        .host = test_host,
        .verify = .insecure,
        .hybrid = .empty,
        .advertised_groups = &.{.secp256r1},
        .key_share_groups = &.{.secp384r1},
    };
    try testing.expectError(error.InvalidHybridPolicy, share_not_advertised.validate());

    const hybrid_without_policy: tls.Client.Options = .{
        .host = test_host,
        .verify = .insecure,
        .hybrid = .empty,
        .advertised_groups = &.{.x25519_mlkem768},
    };
    if (tls_core.capabilities.supportsHybridGroup(.client, .x25519_mlkem768)) {
        try testing.expectError(error.InvalidHybridPolicy, hybrid_without_policy.validate());
    } else {
        try testing.expectError(error.HybridGroupUnavailable, hybrid_without_policy.validate());
    }
}

// RFC 8446 §4.2.7, §4.2.8, RFC 10024 — pinning advertised_groups and
// key_share_groups to a single hybrid group emits a ClientHello with only that
// group in supported_groups and key_share, with no classical fallback.
test "ClientOptions: advertised_groups pins a hybrid-only ClientHello on the wire" {
    if (comptime !tls_core.capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;

    const io = testIo();
    const pq_groups = [_]tls_core.kex.NamedGroup{.x25519_mlkem768};
    const pq_hybrid: tls_core.ClientHandshake.HybridPolicy = .{
        .supported_groups = &pq_groups,
        .initial_key_share = .x25519_mlkem768,
        .classical_fallback = .reject,
    };

    const share_configs = [_]?[]const tls_core.kex.NamedGroup{ &pq_groups, null };
    for (share_configs) |key_share_groups| {
        const fds = try socketPair();

        var capture: CaptureClientHelloCtx = .{ .fd = fds[1] };
        const peer: std.Thread = try .spawn(.{}, captureClientHelloRun, .{&capture});

        var conn: tls.Client = undefined;
        var scratch: tls.Client.Scratch = .init;
        const connect_result = conn.connect(io, streamFor(fds[0]), .{
            .host = test_host,
            .verify = .insecure,
            .hybrid = pq_hybrid,
            .advertised_groups = &pq_groups,
            .key_share_groups = key_share_groups,
        }, &scratch);
        peer.join();
        if (capture.err) |err| return err;
        try testing.expectError(error.HandshakeProtocolError, connect_result);

        try testing.expect(capture.record_len > frame.header_len);
        const record = capture.storage.buffer[0..capture.record_len];
        const parsed = try tls_core.client_hello.parse(record[frame.header_len..], .{});
        try testing.expect(parsed.groups.contains(.x25519_mlkem768));
        try testing.expect(!parsed.groups.contains(.x25519));
        try testing.expect(!parsed.groups.contains(.secp256r1));
        try testing.expect(!parsed.groups.contains(.secp384r1));
        try testing.expect(!parsed.groups.contains(.secp256r1_mlkem768));
        try testing.expect(!parsed.groups.contains(.secp384r1_mlkem1024));
        try testing.expectEqual(@as(usize, 1), parsed.hybrid_key_shares.len);
        try testing.expectEqual(.x25519_mlkem768, parsed.hybrid_key_shares.get(0).group);
        try testing.expect(parsed.public_key == null);
        try testing.expect(parsed.public_key_p256 == null);
        try testing.expect(parsed.public_key_p384 == null);
    }
}

// RFC 8446 §4.2.7, RFC 10024 — a hybrid-only client completes a handshake with
// a hybrid-capable server and fails against a classical-only server.
test "ClientOptions: hybrid-only connects to hybrid server and fails classical" {
    if (comptime !tls_core.capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;

    const io = testIo();
    const pq_groups = [_]tls_core.kex.NamedGroup{.x25519_mlkem768};
    const pq_options: tls.Client.Options = .{
        .host = test_host,
        .verify = .insecure,
        .hybrid = .{
            .supported_groups = &pq_groups,
            .initial_key_share = .x25519_mlkem768,
            .classical_fallback = .reject,
        },
        .advertised_groups = &pq_groups,
        .key_share_groups = &pq_groups,
    };
    try pq_options.validate();

    // Hybrid-capable server succeeds on the pinned hybrid group.
    {
        const fds = try socketPair();
        defer _ = std.c.close(fds[0]);

        var sctx: ServerCtx = .{
            .fd = fds[1],
            .steps = &.{ .{ .send = "ok" }, .close },
        };
        const server = try spawnServer(&sctx);

        var conn: tls.Client = undefined;
        var scratch: tls.Client.Scratch = .init;
        try conn.connect(io, streamFor(fds[0]), pq_options, &scratch);
        defer conn.deinit();

        try testing.expectEqual(.x25519_mlkem768, conn.info().group);

        var buf: [2]u8 = undefined;
        const n = try conn.reader().readSliceShort(&buf);
        try testing.expectEqualStrings("ok", buf[0..n]);

        conn.close();
        server.join();
        if (sctx.err) |err| return err;
    }

    // Classical-only server cannot negotiate any group offered by the client.
    {
        const fds = try socketPair();
        var sctx: ServerCtx = .{
            .fd = fds[1],
            .hybrid_groups = &.{},
            .steps = &.{},
        };
        const server = try spawnServer(&sctx);

        var conn: tls.Client = undefined;
        var scratch: tls.Client.Scratch = .init;
        try testing.expectError(
            error.TlsAlertReceived,
            conn.connect(io, streamFor(fds[0]), pq_options, &scratch),
        );
        conn.deinit();
        server.join();
        // Server rejects the hybrid-only ClientHello with
        // KeyExchangePolicyRejected, which tls.errors classifies as `.options`.
        try testing.expectEqual(
            @as(?anyerror, error.InvalidOptions),
            sctx.err,
        );
    }
}

// RFC 8446 §4.2.7 — pinning a P-384 group without a hybrid P-384 policy still
// generates and derives the P-384 keypair required by ClientHandshake.
test "ClientOptions: advertised_groups with secp384r1 derives a P-384 keypair" {
    const io = testIo();
    const fds = try socketPair();

    var capture: CaptureClientHelloCtx = .{ .fd = fds[1] };
    const peer: std.Thread = try .spawn(.{}, captureClientHelloRun, .{&capture});

    var conn: tls.Client = undefined;
    var scratch: tls.Client.Scratch = .init;
    const connect_result = conn.connect(io, streamFor(fds[0]), .{
        .host = test_host,
        .verify = .insecure,
        .hybrid = .empty,
        .advertised_groups = &.{.secp384r1},
    }, &scratch);
    peer.join();
    if (capture.err) |err| return err;
    try testing.expectError(error.HandshakeProtocolError, connect_result);

    const record = capture.storage.buffer[0..capture.record_len];
    const parsed = try tls_core.client_hello.parse(record[frame.header_len..], .{});
    try testing.expect(parsed.groups.contains(.secp384r1));
    try testing.expect(!parsed.groups.contains(.x25519));
    try testing.expect(!parsed.groups.contains(.secp256r1));
    try testing.expect(parsed.public_key_p384 != null);
    try testing.expect(parsed.public_key == null);
    try testing.expect(parsed.public_key_p256 == null);
}
