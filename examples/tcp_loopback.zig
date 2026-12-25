//! TLS 1.3 client/server handshake over real TCP loopback.
//!
//! Both engines run in the same process, connected by a real `net.Stream`
//! over 127.0.0.1. This is the smallest end-to-end proof that tls's Sans-I/O
//! API composes with actual sockets: no OpenSSL, no external processes.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Server = Io.net.Server;
const Stream = Io.net.Stream;

const fixtures = @import("fixtures");
const tls = @import("tls");

// Test fixtures: ECDSA P-256 server certificate and signing scalar.
const cert_der: []const u8 = &fixtures.server_ecdsa_cert_der;
const scalar: []const u8 = &fixtures.server_ecdsa_scalar;

const host = "127.0.0.1";
const server_name = "ztls.server.test";
const port: u16 = 0; // OS-assigned ephemeral port

const ServerCtx = struct {
    io: Io,
    listener: *Server,
    keypair: tls.x25519.KeyPair,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const client_keypair: tls.x25519.KeyPair = try .generate();
    const server_keypair: tls.x25519.KeyPair = try .generate();

    // ── Start TCP server on an ephemeral port ────────────────
    const addr: IpAddress = try .parse(host, port);
    var server_listener = try addr.listen(io, .{ .reuse_address = true });
    defer server_listener.deinit(io);
    const actual_port = server_listener.socket.address.getPort();
    print("[tcp]    server listening on {s}:{d}\n", .{ host, actual_port });

    // ── Spawn server thread (blocks in accept) ───────────────
    var sctx: ServerCtx = .{ .io = io, .listener = &server_listener, .keypair = server_keypair };
    const server_thread: std.Thread = try .spawn(.{}, serverRun, .{&sctx});

    // ── Run client ─────────────────────────
    try clientRun(io, client_keypair, actual_port);

    server_thread.join();
    print("\n=== TCP loopback OK ===\n", .{});
}

fn serverRun(ctx: *ServerCtx) !void {
    const io = ctx.io;
    const stream = try ctx.listener.accept(io);
    defer stream.close(io);
    print("[server] accepted connection\n", .{});

    var random: tls.Random = .empty;
    io.random(&random.data);

    var signer: tls.signature.PrivateKey = try .fromP256Scalar(scalar[0..32]);
    defer signer.deinit();
    var hs: tls.ServerHandshake = .init(
        .{
            .alpn_protocols = &.{"h2"},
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
        const n = try tls.io.fill(io, stream, &rb);
        if (n == 0) return error.ClientClosed;
        while (try rb.next()) |record| {
            const ev = try hs.handleRecord(record, &out.buffer);
            switch (ev) {
                .write => |w| {
                    try tls.io.writeAll(io, stream, w);
                    hs.completeWrite();
                    if (try hs.sendServerFlightBuffered(&flight)) |flight_bytes| {
                        try tls.io.writeAll(io, stream, flight_bytes);
                        hs.completeWrite();
                    }
                },
                .none => {},
                // A ticket is server-issued (RFC 8446 §4.6.1): this loop is the
                // server, so the engine cannot report one.
                .application_data, .closed, .key_update => return error.UnexpectedDuringHandshake,
                .new_session_ticket => return error.UnexpectedDuringHandshake,
            }
        }
    }
    print("[server] handshake complete (ALPN={s})\n", .{hs.selectedAlpnProtocol().?});

    // Read one application-data request and respond.
    while (true) {
        const n = try tls.io.fill(io, stream, &rb);
        if (n == 0) return error.ClientClosed;
        while (try rb.next()) |record| {
            const ev = try hs.handleRecord(record, &out.buffer);
            switch (ev) {
                .application_data => |data| {
                    if (!std.mem.startsWith(u8, data, "GET ")) return error.UnexpectedRequest;
                    const response = "HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nhello";
                    const rec = try hs.sendApplicationData(response, &out.buffer);
                    try tls.io.writeAll(io, stream, rec);
                    hs.completeWrite();
                    const close = try hs.sendAlert(.close_notify, &out.buffer);
                    try tls.io.writeAll(io, stream, close);
                    hs.completeWrite();
                    return;
                },
                .write => |w| {
                    try tls.io.writeAll(io, stream, w);
                    hs.completeWrite();
                },
                .closed => return,
                .key_update => |ku| {
                    if (ku.response) |w| {
                        try tls.io.writeAll(io, stream, w);
                        hs.completeWrite();
                    }
                },
                .new_session_ticket => return error.UnexpectedServerEvent,
                .none => {},
            }
        }
    }
}

fn clientRun(io: Io, client_keypair: tls.x25519.KeyPair, actual_port: u16) !void {
    const addr: IpAddress = try .parse(host, actual_port);
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    print("[client] connected to {s}:{d}\n", .{ host, actual_port });

    var random: tls.Random = .empty;
    io.random(&random.data);

    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = server_name,
        .now_sec = Io.Timestamp.now(io, .real).toSeconds(),
        .random = random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{"h2"},
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();

    // For a real deployment, load the OS trust store or a known root.
    // Here the server uses a self-signed test fixture, so we skip chain
    // anchoring and rely on hostname + signature verification only.

    var out: tls.ClientHandshake.OutBuffer = .empty;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    try tls.io.writeAll(io, stream, try hs.start(&out.buffer));
    hs.completeWrite();
    print("[client] ClientHello sent → state={s}\n", .{@tagName(hs.state())});

    while (!hs.isConnected()) {
        const n = try tls.io.fill(io, stream, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out.buffer)) {
            .write => |w| {
                try tls.io.writeAll(io, stream, w);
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

    const request = "GET / HTTP/1.0\r\n\r\n";
    try tls.io.writeAll(io, stream, try hs.sendApplicationData(request, &out.buffer));
    hs.completeWrite();
    print("[client] sent: {s}", .{request});

    while (true) {
        const n = try tls.io.fill(io, stream, &rb);
        if (n == 0) break;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out.buffer)) {
            .application_data => |data| {
                print("[client] received: {s}\n", .{data});
            },
            .write => |w| {
                try tls.io.writeAll(io, stream, w);
                hs.completeWrite();
            },
            .closed => return,
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(io, stream, w);
                    hs.completeWrite();
                }
            },
            .new_session_ticket => {},
            .none => {},
        };
    }
}
