//! TLS 1.3 io_uring client/server ping-pong over TCP loopback.
//!
//! This is the deterministic counterpart to `iouring_client.zig`: both peers
//! live in one process, the server binds an ephemeral loopback port, and all TLS
//! socket reads/writes use io_uring. Blocking `listen`/`accept`/`connect` setup
//! is intentionally boring; the point is proving tls's Sans-I/O record driver
//! composes with io_uring for the TLS data path.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const mem = std.mem;
const IoUring = std.os.linux.IoUring;
const builtin = @import("builtin");

const fixtures = @import("fixtures");
const tls = @import("tls");

comptime {
    if (builtin.os.tag != .linux) @compileError("iouring_pingpong is Linux-only");
}

// Test fixtures: ECDSA P-256 server certificate and signing scalar.
const cert_der: []const u8 = &fixtures.server_ecdsa_cert_der;
const scalar: []const u8 = &fixtures.server_ecdsa_scalar;

const host = "127.0.0.1";
const server_name = "ztls.server.test";
const port: u16 = 0;
const alpn = "pingpong";
const rounds = 4;

const ServerCtx = struct {
    io: Io,
    listener: *Io.net.Server,
    keypair: tls.x25519.KeyPair,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const client_keypair: tls.x25519.KeyPair = try .generate();
    const server_keypair: tls.x25519.KeyPair = try .generate();

    const addr: IpAddress = try .parse(host, port);
    // Loopback-only convenience so repeated CI/dev runs do not trip over
    // TIME_WAIT; don't cargo-cult this into public listener code.
    var server_listener = try addr.listen(io, .{ .reuse_address = true });
    defer server_listener.deinit(io);
    const actual_port = server_listener.socket.address.getPort();
    print("[iouring] server listening on {s}:{d}\n", .{ host, actual_port });

    var sctx: ServerCtx = .{ .io = io, .listener = &server_listener, .keypair = server_keypair };
    const server_thread: std.Thread = try .spawn(.{}, serverRun, .{&sctx});

    try clientRun(io, client_keypair, actual_port);

    server_thread.join();
    print("\n=== io_uring ping-pong OK ===\n", .{});
}

fn serverRun(ctx: *ServerCtx) !void {
    const io = ctx.io;
    var ring: IoUring = try .init(8, 0);
    defer ring.deinit();

    const stream = try ctx.listener.accept(io);
    defer stream.close(io);
    print("[server] accepted connection\n", .{});

    var random: tls.Random = undefined;
    io.random(&random.data);

    var signer: tls.signature.PrivateKey = try .fromP256Scalar(scalar[0..32]);
    defer signer.deinit();
    var hs: tls.ServerHandshake = .init(
        .{
            .alpn_protocols = &.{alpn},
            .credentials = .{ .single = try .init(.init(&.{cert_der}), signer.signer()) },
        },
        .{
            .keypairs = try .init(ctx.keypair),
            .random = random,
        },
    );
    defer hs.deinit();

    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);
    var out: tls.ServerHandshake.OutBuffer = .empty;
    var flight: tls.ServerHandshake.FlightBuffer = .empty;

    while (!hs.isConnected()) {
        const n = try recvIntoRecordBuffer(&ring, stream.socket.handle, &rb);
        if (n == 0) return error.ClientClosed;
        while (try rb.next()) |record| {
            const ev = try hs.handleRecord(record, &out.buffer);
            switch (ev) {
                .write => |w| {
                    try sendAll(&ring, stream.socket.handle, w);
                    hs.completeWrite();
                    if (try hs.sendServerFlightBuffered(&flight)) |flight_bytes| {
                        try sendAll(&ring, stream.socket.handle, flight_bytes);
                        hs.completeWrite();
                    }
                },
                .none => {},
                // A ticket is server-issued (RFC 8446 §4.6.1); this is the
                // server handshake loop.
                .application_data, .closed, .key_update => return error.UnexpectedDuringHandshake,
                .new_session_ticket => return error.UnexpectedDuringHandshake,
            }
        }
    }
    print("[server] handshake complete (ALPN={s})\n", .{hs.selectedAlpnProtocol().?});

    var round: usize = 1;
    var msg_buf: [64]u8 = undefined;
    while (true) {
        const n = try recvIntoRecordBuffer(&ring, stream.socket.handle, &rb);
        if (n == 0) return error.ClientClosed;
        while (try rb.next()) |record| {
            const ev = try hs.handleRecord(record, &out.buffer);
            switch (ev) {
                .application_data => |data| {
                    if (!mem.eql(u8, data, ping(&msg_buf, round))) {
                        return error.UnexpectedPing;
                    }
                    const rec = try hs.sendApplicationData(pong(&msg_buf, round), &out.buffer);
                    try sendAll(&ring, stream.socket.handle, rec);
                    hs.completeWrite();
                    round += 1;
                },
                .write => |w| {
                    try sendAll(&ring, stream.socket.handle, w);
                    hs.completeWrite();
                },
                .closed => {
                    const close = try hs.sendAlert(.close_notify, &out.buffer);
                    try sendAll(&ring, stream.socket.handle, close);
                    hs.completeWrite();
                    return;
                },
                .key_update => |ku| {
                    if (ku.response) |w| {
                        try sendAll(&ring, stream.socket.handle, w);
                        hs.completeWrite();
                    }
                },
                // A ticket is server-issued (RFC 8446 §4.6.1); this is not.
                .new_session_ticket => return error.UnexpectedServerEvent,
                .none => {},
            }
        }
    }
}

fn clientRun(io: Io, client_keypair: tls.x25519.KeyPair, actual_port: u16) !void {
    var ring: IoUring = try .init(8, 0);
    defer ring.deinit();

    const addr: IpAddress = try .parse(host, actual_port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    print("[client] connected to {s}:{d}\n", .{ host, actual_port });

    var random: tls.Random = undefined;
    io.random(&random.data);

    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = server_name,
        .now_sec = Io.Timestamp.now(io, .real).toSeconds(),
        .random = random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{alpn},
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();

    var out: tls.ClientHandshake.OutBuffer = .empty;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    try sendAll(&ring, stream.socket.handle, try hs.start(&out.buffer));
    hs.completeWrite();
    print("[client] ClientHello sent → state={s}\n", .{@tagName(hs.state())});

    while (!hs.isConnected()) {
        const n = try recvIntoRecordBuffer(&ring, stream.socket.handle, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out.buffer)) {
            .write => |w| {
                try sendAll(&ring, stream.socket.handle, w);
                hs.completeWrite();
            },
            .application_data,
            .closed,
            .key_update,
            .new_session_ticket,
            => return error.UnexpectedDuringHandshake,
            .none => {},
        };
    }
    print("[client] handshake complete (ALPN={s})\n", .{hs.selectedAlpnProtocol().?});

    var msg_buf: [64]u8 = undefined;
    var round: usize = 1;
    const first = try hs.sendApplicationData(ping(&msg_buf, round), &out.buffer);
    try sendAll(&ring, stream.socket.handle, first);
    hs.completeWrite();

    while (true) {
        const n = try recvIntoRecordBuffer(&ring, stream.socket.handle, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out.buffer)) {
            .application_data => |data| {
                if (!mem.eql(u8, data, pong(&msg_buf, round))) {
                    return error.UnexpectedPong;
                }
                print("[client] received: {s}", .{data});
                if (round == rounds) {
                    const close = try hs.sendAlert(.close_notify, &out.buffer);
                    try sendAll(&ring, stream.socket.handle, close);
                    hs.completeWrite();
                    return;
                }
                round += 1;
                const rec = try hs.sendApplicationData(ping(&msg_buf, round), &out.buffer);
                try sendAll(&ring, stream.socket.handle, rec);
                hs.completeWrite();
            },
            .write => |w| {
                try sendAll(&ring, stream.socket.handle, w);
                hs.completeWrite();
            },
            .closed => return,
            .key_update => |ku| {
                if (ku.response) |w| {
                    try sendAll(&ring, stream.socket.handle, w);
                    hs.completeWrite();
                }
            },
            .new_session_ticket => {},
            .none => {},
        };
    }
}

fn sendAll(ring: *IoUring, fd: std.posix.fd_t, bytes: []const u8) !void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        _ = try ring.send(1, fd, bytes[sent..], 0);
        _ = try ring.submit();
        const cqe = try ring.copy_cqe();
        if (cqe.err() != .SUCCESS) return error.IoUringFailed;
        if (cqe.res == 0) return error.PeerClosed;
        sent += @intCast(cqe.res);
    }
}

fn recvIntoRecordBuffer(ring: *IoUring, fd: std.posix.fd_t, rb: *tls.RecordBuffer) !usize {
    const writable = rb.writable();
    _ = try ring.recv(2, fd, .{ .buffer = writable }, 0);
    _ = try ring.submit();
    const cqe = try ring.copy_cqe();
    if (cqe.err() != .SUCCESS) return error.IoUringFailed;
    if (cqe.res == 0) return 0;
    const n: usize = @intCast(cqe.res);
    rb.advance(n);
    return n;
}

fn ping(buf: []u8, round: usize) []const u8 {
    return mem.print(buf, "ping {d}\n", .{round}) catch unreachable;
}

fn pong(buf: []u8, round: usize) []const u8 {
    return mem.print(buf, "pong {d}\n", .{round}) catch unreachable;
}
