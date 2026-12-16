//! Generate deterministic-ish client replay fixtures from OpenSSL.
//!
//! The client side is deterministic (fixed keypair + random); OpenSSL still
//! chooses fresh server randomness/key_share. The generated records are then
//! frozen into a txtar archive for replay benchmarks.

const std = @import("std");
const heap = std.heap;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const tls = @import("tls");

const inputs = @import("replay_inputs.zig");
// One source for the recording client's fixed inputs. The replay in
// `replay_fixture.zig` rebuilds this exact ClientHello to drive the capture, so
// a second copy of these constants would rot into a silently unreplayable
// fixture. This generator is a separate module and cannot import `root.zig`,
// so it reconstructs the typed values from the same raw bytes.
const replay_host_name = inputs.host_name;

const client_random: tls.Random = .{ .data = inputs.client_random };
const client_keypair: tls.x25519.KeyPair = .{
    .secret_key = .init(inputs.client_secret),
    .public_key = .init(inputs.client_public),
};

fn clientP256Keypair() !tls.kex.p256.KeyPair {
    return .generateDeterministic(.init(inputs.client_p256_seed));
}

const host = "127.0.0.1";
const base_port = 15433;

const Suite = struct {
    name: []const u8,
    file: []const u8,
};

const suites = [_]Suite{
    .{ .name = "TLS_AES_128_GCM_SHA256", .file = "aes128" },
    .{ .name = "TLS_CHACHA20_POLY1305_SHA256", .file = "chacha20" },
    .{ .name = "TLS_AES_256_GCM_SHA384", .file = "aes256" },
};

pub fn connectWithRetry(io: Io, port: u16) !Io.net.Stream {
    const addr: Io.net.IpAddress = try .parse(host, port);
    for (0..100) |_| {
        return addr.connect(io, .{ .mode = .stream }) catch {
            const delay: Io.Duration = .fromNanoseconds(20 * std.time.ns_per_ms);
            io.sleep(delay, .awake) catch return error.ServerNeverCameUp;
            continue;
        };
    }
    return error.ServerNeverCameUp;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};

    // txtar parsers expect the archive to start at file markers; keep metadata
    // in source comments rather than emitting leading prose here.
    for (suites, 0..) |suite, i| {
        const port: u16 = base_port + @as(u16, @intCast(i));
        const records = try captureSuite(init.io, arena, suite.name, port);
        try stdout.print("\n-- {s}.records.b64 --\n", .{suite.file});
        const encoder = std.base64.standard.Encoder;
        const n = encoder.calcSize(records.len);
        const encoded = try arena.alloc(u8, n);
        _ = encoder.encode(encoded, records);
        try stdout.print("{s}\n", .{encoded});
    }
}

fn captureSuite(io: Io, arena: Allocator, suite: []const u8, port: u16) ![]u8 {
    var server = try startServer(io, arena, suite, port);
    defer server.kill(io);

    const stream = try connectWithRetry(io, port);
    defer stream.close(io);

    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        // Both halves of the hello must be reproducible: the replay rebuilds
        // this exact ClientHello to drive the captured transcript.
        .keypairs = .initWithP256(client_keypair, try clientP256Keypair()),
        .host_name = replay_host_name,
        .now_sec = 0,
        .random = client_random,
        // Fixture capture replays bytes; the self-signed test cert has no anchor.
        .insecure_no_chain_anchor = true,
        // Keep the capture classical so its transcript stays reproducible from
        // fixed inputs: a hybrid hello draws its ML-KEM key from the RNG.
        .hybrid = .empty,
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();
    var out: [1024]u8 = undefined;
    try tls.io.writeAll(io, stream, try hs.start(&out));
    hs.completeWrite();

    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    var records: std.ArrayList(u8) = .empty;
    errdefer records.deinit(arena);

    while (!hs.isConnected()) {
        const n = try tls.io.fill(io, stream, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| {
            try records.appendSlice(arena, record);
            switch (try hs.handleRecord(record, &out)) {
                .write => |w| {
                    try tls.io.writeAll(io, stream, w);
                    hs.completeWrite();
                },
                .none => {},
                .application_data,
                .closed,
                .key_update,
                .new_session_ticket,
                => return error.UnexpectedDuringHandshake,
            }
        }
    }

    return records.toOwnedSlice(arena);
}

fn startServer(io: Io, arena: Allocator, suite: []const u8, port: u16) !std.process.Child {
    const port_str = try arena.print("{d}", .{port});
    return std.process.spawn(io, .{
        .argv = &.{
            "openssl",                   "s_server",
            "-tls1_3",                   "-ciphersuites",
            suite,                       "-key",
            "tests/fixtures/server.key", "-cert",
            "tests/fixtures/server.crt", "-port",
            port_str,                    "-www",
            "-quiet",
        },
        .stdout = .ignore,
        .stderr = .ignore,
    });
}
