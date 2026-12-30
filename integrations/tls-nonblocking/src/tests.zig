//! Public API tests over a byte stream with deterministic fragmentation.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const posix = std.posix;
const testing = std.testing;
const builtin = @import("builtin");

const fixtures = @import("fixtures");
const tls = @import("tls");
const PrivateKey = tls.signature.PrivateKey;
const transport = @import("tls_nonblocking");
const Server = transport.Server;
const SocketClient = transport.SocketClient;
const anchors = @import("tls_nonblocking").anchors;
const TransportClient = @import("tls_nonblocking").Client;

const interop_tests = @import("interop_tests.zig");

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

comptime {
    _ = interop_tests;
    _ = SocketClient;
}
const frame = tls.frame;
const cert = &fixtures.server_ecdsa_cert_der;
const scalar = &fixtures.server_ecdsa_scalar;

fn expectedFingerprint(der: []const u8) tls.certificate.Fingerprint {
    var fingerprint: tls.certificate.Fingerprint = undefined;
    std.crypto.hash.sha2.Sha256.hash(der, &fingerprint, .{});
    return fingerprint;
}

const Pair = struct {
    server: Server,
    client: tls.ClientHandshake,
    key: ?PrivateKey,
    record: [tls.RecordBuffer.min_storage]u8,
    out: [frame.max_wire_record_len]u8,
    scratch: Server.HandshakeScratch,
    certificate: [cert.len]u8,
    client_record: [tls.RecordBuffer.min_storage]u8,
    client_out: [frame.max_wire_record_len]u8,
    client_reassembly: [tls.ClientHandshake.recommended_handshake_storage]u8,
    client_leaf_key: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined,
    client_rb: tls.RecordBuffer,
    client_pending: []const u8,

    fn init(self: *Pair, supported_suites: []const tls.CipherSuite) !void {
        self.key = try .fromP256Scalar(scalar);
        errdefer if (self.key) |*key| key.deinit();
        @memcpy(&self.certificate, cert);
        try self.initClient();
        errdefer self.client.deinit();
        try self.initServer(.{
            .supported_suites = supported_suites,
            .alpn_protocols = &.{"h2"},
        }, .{
            .keypairs = try .init(try .generate()),
            .random = .init(@splat(0x72)),
        });
    }

    fn initRecordLimit(self: *Pair, limit: u16) !void {
        self.key = try .fromP256Scalar(scalar);
        errdefer if (self.key) |*key| key.deinit();
        @memcpy(&self.certificate, cert);
        try self.initClientWithRecordLimit(limit);
        errdefer self.client.deinit();
        try self.initServer(.{
            .supported_suites = &.{.aes_128_gcm_sha256},
            .alpn_protocols = &.{"h2"},
            .record_size_limit = limit,
        }, .{
            .keypairs = try .init(try .generate()),
            .random = .init(@splat(0x72)),
        });
    }

    fn initWithOptions(
        self: *Pair,
        options: *const Server.Options,
        config: tls.ServerHandshake.Config,
    ) !void {
        self.key = null;
        try self.initClient();
        errdefer self.client.deinit();
        try self.server.init(
            options,
            &self.scratch,
            config,
            .{ .record = &self.record, .out = &self.out },
        );
    }

    fn initClient(self: *Pair) !void {
        return self.initClientWithAlpn(&.{ "http/1.1", "h2" });
    }

    fn initClientWithAlpn(self: *Pair, alpn: []const []const u8) !void {
        self.client = .init(.{
            .keypairs = try .init(try .generate()),
            .host_name = "ztls.server.test",
            .now_sec = 1_790_000_000,
            .random = .init(@splat(0x31)),
            .insecure_no_chain_anchor = true,
            .alpn_protocols = alpn,
            .reassembly = &self.client_reassembly,
            .leaf_key_storage = &self.client_leaf_key,
        });
        self.client_rb = .init(&self.client_record);
        self.client_pending = &.{};
    }

    fn initClientWithRecordLimit(self: *Pair, limit: u16) !void {
        self.client = .init(.{
            .keypairs = try .init(try .generate()),
            .host_name = "ztls.server.test",
            .now_sec = 1_790_000_000,
            .random = .init(@splat(0x31)),
            .insecure_no_chain_anchor = true,
            .alpn_protocols = &.{ "http/1.1", "h2" },
            .record_size_limit = limit,
            .reassembly = &self.client_reassembly,
            .leaf_key_storage = &self.client_leaf_key,
        });
        self.client_rb = .init(&self.client_record);
        self.client_pending = &.{};
    }

    fn initServer(
        self: *Pair,
        server_config: tls.ServerHandshake.ServerConfig,
        config: tls.ServerHandshake.Config,
    ) !void {
        try self.initServerWithBuffers(server_config, config, .{
            .record = &self.record,
            .out = &self.out,
        }, null);
    }

    fn initServerWithBuffers(
        self: *Pair,
        server_config: tls.ServerHandshake.ServerConfig,
        config: tls.ServerHandshake.Config,
        buffers: Server.Buffers,
        overflow_pool: ?*Server.OverflowPool,
    ) !void {
        var listener_config = server_config;
        listener_config.credentials = .{ .single = try .init(
            .singleCert(&self.certificate),
            self.key.?.signer(),
        ) };
        try self.server.init(
            &.{ .handshake = listener_config, .overflow_pool = overflow_pool },
            &self.scratch,
            config,
            buffers,
        );
    }

    fn deinit(self: *Pair) void {
        self.server.deinit();
        self.client.deinit();
        if (self.key) |*key| key.deinit();
        std.crypto.secureZero(u8, &self.record);
        std.crypto.secureZero(u8, &self.out);
        std.crypto.secureZero(u8, &self.scratch.storage);
        std.crypto.secureZero(u8, &self.certificate);
        std.crypto.secureZero(u8, &self.client_record);
        std.crypto.secureZero(u8, &self.client_out);
        std.crypto.secureZero(u8, &self.client_reassembly);
        self.* = undefined;
    }

    fn input(self: *Pair, bytes: []const u8) !void {
        const dest = self.server.receiveBuffer();
        try testing.expect(dest.len >= bytes.len);
        @memcpy(dest[0..bytes.len], bytes);
        self.server.received(bytes.len);
    }

    fn clientRecord(self: *Pair, bytes: []const u8) !void {
        try self.input(bytes);
        self.client.completeWrite();
    }

    fn inputAvailable(self: *Pair, bytes: []const u8) !usize {
        const destination = self.server.receiveBuffer();
        const n = @min(destination.len, bytes.len);
        if (n == 0) return error.NoInputSpace;
        @memcpy(destination[0..n], bytes[0..n]);
        self.server.received(n);
        return n;
    }

    fn initSmall(self: *Pair, pool: ?*Server.OverflowPool, out: []u8) !void {
        try self.init(&.{.aes_128_gcm_sha256});
        self.server.deinit();
        try self.initServerWithBuffers(.{
            .supported_suites = &.{.aes_128_gcm_sha256},
            .alpn_protocols = &.{"h2"},
        }, .{
            .keypairs = try .init(try .generate()),
            .random = .init(@splat(0x72)),
        }, .{ .record = self.record[0..8192], .out = out }, pool);
    }

    fn handshake(self: *Pair, fragment: u16, first_app: ?[]const u8) !void {
        self.client_pending = try self.client.start(&self.client_out);
        try self.finishHandshake(fragment, first_app);
    }

    fn finishHandshake(self: *Pair, fragment: u16, first_app: ?[]const u8) !void {
        for (0..100_000) |_| {
            if (self.client_pending.len != 0) {
                const n = @min(fragment, self.client_pending.len);
                try self.input(self.client_pending[0..n]);
                self.client_pending = self.client_pending[n..];
                if (self.client_pending.len == 0) {
                    self.client.completeWrite();
                    if (self.client.isConnected()) {
                        if (first_app) |app| {
                            const record = try self.client.sendApplicationData(
                                app,
                                &self.client_out,
                            );
                            try self.clientRecord(record);
                        }
                    }
                }
            }
            const wire = self.server.sendBuffer();
            if (wire.len != 0) {
                const n = @min(fragment, wire.len);
                const dest = self.client_rb.writable();
                try testing.expect(dest.len >= n);
                @memcpy(dest[0..n], wire[0..n]);
                self.client_rb.advance(n);
                self.server.sent(n);
                while (try self.client_rb.next()) |record| {
                    switch (try self.client.handleRecord(record, &self.client_out)) {
                        .write => |bytes| self.client_pending = bytes,
                        .none => {},
                        else => return error.UnexpectedEvent,
                    }
                }
            }
            switch (try self.server.next()) {
                .handshake_complete => return,
                .need_input, .need_output, .progress => {},
                else => return error.UnexpectedEvent,
            }
        }
        return error.NoProgress;
    }

    fn output(self: *Pair, fragment: u16) !void {
        for (0..frame.max_wire_record_len) |_| {
            const wire = self.server.sendBuffer();
            if (wire.len == 0) return;
            const n = @min(fragment, wire.len);
            const dest = self.client_rb.writable();
            try testing.expect(dest.len >= n);
            @memcpy(dest[0..n], wire[0..n]);
            self.client_rb.advance(n);
            self.server.sent(n);
        }
        return error.NoProgress;
    }

    fn applicationOutput(self: *Pair, expected: []const u8) !void {
        try self.output(1);
        const record = (try self.client_rb.next()).?;
        const event = try self.client.receiveRecord(record);
        try testing.expectEqualStrings(expected, event.application_data);
    }
};

const suites = [_]tls.CipherSuite{
    .aes_128_gcm_sha256,
    .aes_256_gcm_sha384,
    .chacha20_poly1305_sha256,
};

// A live connection owns only its compact session; handshake-sized storage is
// pooled independently by concurrent handshakes rather than by live slots.
test "server storage: established slots exclude handshake scratch" {
    // #275 flattened Engine/Established/state into inline fields, encoded
    // pending plaintext as an offset and length, and folded resumed into the
    // flag set: OpenSSL 312 B, BoringSSL 1,448 B, AWS-LC 1,464 B, native
    // 1,248 B on aarch64 and 1,600 B on x86_64. The tail over the embedded
    // EstablishedSession is at most 144 B rounded up to the slot alignment:
    // native x86_64's 64-byte alignment rounds it to 192 B. #280 adds an
    // optional leaf fingerprint, so the backstop grows by 64 B.
    const server_slack: usize = comptime std.mem.alignForward(usize, 208, @alignOf(Server));
    // #270 shrank ServerHandshake below its old 4x headroom; the live slot is
    // still less than half the handshake engine on every backend. #269 removed
    // the inline 2,594-byte leaf public key: ServerHandshake 4,760 -> 2,416
    // OpenSSL, 4,144 AWS-LC, 4,112 BoringSSL, and 3,872 native. #274 shrank
    // the suite, dropped the parsed peer-share array, and trimmed unused
    // handshake fields: 2,080 OpenSSL, 3,808 AWS-LC, 3,776 BoringSSL, 3,536
    // native aarch64 (3,632 with crypto's 496 B in-place unroll8 AeadContext),
    // and 4,032 native x86_64 (crypto's x86_64 AES-GCM cache is 576 B aligned
    // to 64). #281 retains the exporter secret and caller leaf policy. Keep
    // these ceilings equal to the core layout gate on each architecture.
    const server_handshake_ceiling: usize = switch (tls.capabilities.active_backend) {
        .openssl, .@"openssl-approved" => 2144,
        .@"aws-lc", .@"aws-lc-approved" => 3872,
        .boringssl => 3840,
        .native => if (builtin.cpu.arch == .x86_64) 4096 else 3696,
    };
    // #270 shares one 34,544-byte storage array for ClientHello reassembly and
    // the ServerHello response; splitting it back into separate reassembly and
    // flight-output arrays adds 20,354 bytes. #269 adds the 2,592-byte leaf
    // key storage to the scratch: OpenSSL 39,608 B, native 41,072 B. #274
    // shrinks the engine by 336 B: OpenSSL 39,272 B, native 40,736 B aarch64
    // and 41,280 B x86_64.
    comptime {
        assert(@sizeOf(Server) < 4 * 1024);
        assert(@sizeOf(Server) <= @sizeOf(tls.EstablishedSession) + server_slack);
        assert(@sizeOf(tls.RecordBuffer) == 24);
        assert(@sizeOf(tls.ServerHandshake) <= server_handshake_ceiling);
        assert(@sizeOf(Server) * 2 < @sizeOf(tls.ServerHandshake));
        assert(@sizeOf(Server.HandshakeScratch) > @sizeOf(tls.ServerHandshake));
        assert(@sizeOf(Server.HandshakeScratch) < 42 * 1024);
    }
}

// #271 — a live client owns only its compact established session; the client
// handshake engine and its reassembly buffer live in worker scratch, and the
// eager SocketClient keeps its handshake scratch on init's stack.
test "client storage: established slots exclude handshake scratch" {
    // The client tail over the embedded EstablishedClientSession carries the
    // borrowed reassembly slice; 160 bytes rounds up to the slot alignment
    // (192 B on 64-byte-aligned x86_64), mirroring Server. #280 adds an
    // optional leaf fingerprint, so the backstop grows by 64 B.
    const client_slack: usize = comptime std.mem.alignForward(
        usize,
        224,
        @alignOf(TransportClient),
    );
    // #269 removed the inline 2,594-byte leaf public key and phase-scoped the
    // client KEM keys: ClientHandshake 4,720 -> 2,104 OpenSSL, 3,832 AWS-LC,
    // 3,800 BoringSSL, and 3,696 native. #274 shrinks it 336 B more: 1,768
    // OpenSSL, 3,496 AWS-LC, 3,464 BoringSSL, and 3,456 native aarch64 (with
    // crypto's 496 B in-place unroll8 AeadContext), 3,840 native x86_64.
    // #281 retains the exporter secret, peer leaf, and caller leaf policy.
    // Keep these ceilings equal to the core layout gate on each architecture.
    const client_handshake_ceiling: usize = switch (tls.capabilities.active_backend) {
        .openssl, .@"openssl-approved" => 1848,
        .@"aws-lc", .@"aws-lc-approved" => 3576,
        .boringssl => 3544,
        .native => if (builtin.cpu.arch == .x86_64) 3912 else 3520,
    };
    // OpenSSL 69,896 B, native 71,488 B aarch64 and 72,000 B x86_64: the
    // engine plus 64 KiB reassembly and the 2,592-byte leaf key storage.
    // (#274 took 336 B off the engine.) OpenSSL 33,936 B, native 34,864 B
    // aarch64 and 35,264 B x86_64: compact client, record, and out.
    comptime {
        assert(@sizeOf(TransportClient) <= @sizeOf(tls.EstablishedClientSession) + client_slack);
        assert(@sizeOf(tls.ClientHandshake) <= client_handshake_ceiling);
        assert(@sizeOf(TransportClient) * 2 < @sizeOf(tls.ClientHandshake));
        assert(@sizeOf(TransportClient.HandshakeScratch) > @sizeOf(tls.ClientHandshake));
        assert(@sizeOf(TransportClient.HandshakeScratch) < 73 * 1024);
        assert(@sizeOf(SocketClient) < 36 * 1024);
        assert(@sizeOf(SocketClient) < @sizeOf(tls.ClientHandshake) + 32 * 1024);
    }
}

// RFC 8446 §4.1, §4.4.4, §5.1. ALPN follows RFC 7301 §3.2.
test "handshake: one-byte reads and writes, each cipher suite, and coalesced application data" {
    for (suites) |suite| {
        for ([_]u16{ 1, 7, frame.max_wire_record_len }) |fragment| {
            var pair: Pair = undefined;
            try pair.init(&.{suite});
            defer pair.deinit();
            try testing.expect(!pair.server.isConnected());
            try testing.expectEqual(@as(usize, 0), pair.server.sendBuffer().len);
            try testing.expectEqual(.need_input, try pair.server.next());
            try testing.expectEqual(@as(?[]const u8, null), pair.server.selectedAlpn());
            try testing.expectError(error.HandshakeIncomplete, pair.server.write("too soon"));
            try pair.handshake(fragment, "preface");
            try testing.expect(pair.server.isConnected());
            try testing.expectEqualStrings("h2", pair.server.selectedAlpn().?);
            try testing.expectEqualStrings("preface", (try pair.server.next()).application_data);
            pair.server.consumeApplication(7);
            try testing.expectEqual(.need_input, try pair.server.next());
        }
    }
}

// RFC 8446 §4.4.2-§4.4.4 — the caller-driven server authenticates a required
// self-signed client leaf and keeps its fingerprint after extraction.
test "handshake: mutual self-signed fingerprints need no CA bundle" {
    var pair: Pair = undefined;
    try pair.init(&.{.aes_128_gcm_sha256});
    defer pair.deinit();
    var client_key: PrivateKey = try .fromP256Scalar(&fixtures.client_ecdsa_scalar);
    defer client_key.deinit();
    pair.client.core.policy.insecure_no_chain_anchor = false;
    pair.client.core.policy.identity = .leaf_fingerprint;
    pair.client.core.credentials = try .init(
        .init(&.{&fixtures.client_ecdsa_cert_der}),
        client_key.signer(),
    );
    pair.server.deinit();
    try pair.initServer(.{
        .supported_suites = &.{.aes_128_gcm_sha256},
        .alpn_protocols = &.{"h2"},
        .client_auth = .required,
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .init(@splat(0x72)),
    });

    try pair.handshake(7, null);
    try testing.expectEqual(expectedFingerprint(cert), pair.client.peerCertificateFingerprint().?);
    try testing.expectEqual(
        expectedFingerprint(&fixtures.client_ecdsa_cert_der),
        pair.server.clientCertificateFingerprint().?,
    );
}

// RFC 8446 §4.1, §4.4.4. Static listener policy never carries connection state,
// and two in-flight ClientHellos own independent engines and reassembly buffers.
test "fixed slots: concurrent handshakes use independent scratches" {
    var key: PrivateKey = try .fromP256Scalar(scalar);
    defer key.deinit();
    const options: Server.Options = .{ .handshake = .{
        .supported_suites = &suites,
        .alpn_protocols = &.{"h2"},
        .credentials = .{ .single = try .init(.singleCert(cert), key.signer()) },
    } };
    var slow: Pair = undefined;
    try slow.initWithOptions(&options, .{
        .keypairs = try .init(try .generate()),
        .random = .init(@splat(0x72)),
    });
    defer slow.deinit();
    slow.client_pending = try slow.client.start(&slow.client_out);
    try slow.input(slow.client_pending[0..1]);
    slow.client_pending = slow.client_pending[1..];
    try testing.expectEqual(.need_input, try slow.server.next());

    var ready: Pair = undefined;
    try ready.initWithOptions(&options, .{
        .keypairs = try .init(try .generate()),
        .random = .init(@splat(0x73)),
    });
    defer ready.deinit();
    try ready.handshake(7, null);
    try testing.expect(ready.server.isConnected());
    try testing.expect(!slow.server.isConnected());
    try slow.finishHandshake(1, null);
    try testing.expect(slow.server.isConnected());
}

fn retireServerGeneration(pair: *Pair) void {
    assert(pair.server.isConnected());
    assert(pair.server.scratch == null);
    pair.key.?.deinit();
    pair.key = null;
    std.crypto.secureZero(u8, &pair.certificate);
}

// RFC 8446 §4.4.3, §4.6.3, §7.2 — CertificateVerify and its DER are handshake-
// only borrows. A retired generation cannot affect established traffic keys or
// KeyUpdate, even while a replacement generation is still handshaking.
test "credential rotation: retired generation survives traffic and KeyUpdate" {
    var generation_a: Pair = undefined;
    try generation_a.init(&suites);
    defer generation_a.deinit();
    try generation_a.handshake(7, null);

    var generation_b: Pair = undefined;
    try generation_b.init(&suites);
    defer generation_b.deinit();
    generation_b.client_pending = try generation_b.client.start(&generation_b.client_out);
    try generation_b.input(generation_b.client_pending[0..1]);
    generation_b.client_pending = generation_b.client_pending[1..];
    try testing.expectEqual(.need_input, try generation_b.server.next());

    retireServerGeneration(&generation_a);
    for (generation_a.certificate) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try generation_a.clientRecord(try generation_a.client.sendApplicationData(
        "retired inbound",
        &generation_a.client_out,
    ));
    try testing.expectEqualStrings(
        "retired inbound",
        (try generation_a.server.next()).application_data,
    );
    generation_a.server.consumeApplication("retired inbound".len);
    _ = try generation_a.server.write("retired outbound");
    try generation_a.applicationOutput("retired outbound");

    const request = try generation_a.client.sendKeyUpdate(
        &generation_a.client_out,
        .update_requested,
    );
    try generation_a.clientRecord(request);
    try testing.expectEqual(.update_requested, (try generation_a.server.next()).key_update);
    try testing.expectEqual(.need_output, try generation_a.server.next());
    try generation_a.output(1);
    const response = try generation_a.client.receiveRecord((try generation_a.client_rb.next()).?);
    try testing.expectEqual(.update_not_requested, response.key_update);
    _ = try generation_a.server.write("new TX epoch");
    try generation_a.applicationOutput("new TX epoch");
    try generation_a.clientRecord(try generation_a.client.sendApplicationData(
        "new RX epoch",
        &generation_a.client_out,
    ));
    try testing.expectEqualStrings(
        "new RX epoch",
        (try generation_a.server.next()).application_data,
    );
    generation_a.server.consumeApplication("new RX epoch".len);

    try testing.expect(!generation_b.server.isConnected());
    try generation_b.finishHandshake(1, null);
    try testing.expect(generation_b.server.isConnected());
}

// RFC 8446 §4.2.10, §4.5. Early data remains distinct from authenticated data.
test "0-RTT: separate borrowed event and input backpressure before client Finished" {
    const Lookup = struct {
        fn lookup(
            _: *anyopaque,
            query: *const tls.ServerHandshake.PskQuery,
            out: *tls.ServerHandshake.PskEntry,
        ) bool {
            if (!std.mem.eql(u8, query.identity, "early-ticket")) return false;
            out.* = .init(&(@as([32]u8, @splat(0x42))), .aes_128_gcm_sha256);
            out.max_early_data_size = 1024;
            out.alpn = "h2";
            return true;
        }
    };
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    pair.server.deinit();
    var context: u8 = 0;
    try pair.initServer(.{
        .alpn_protocols = &.{"h2"},
        .psk_lookup = .{ .context = &context, .lookup = Lookup.lookup },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    var ticket: tls.ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity("early-ticket");
    ticket.psk.appendSliceAssumeCapacity(&(@as([32]u8, @splat(0x42))));
    ticket.alpn_protocol.appendSliceAssumeCapacity("h2");
    ticket.server_name.appendSliceAssumeCapacity("ztls.server.test");
    try pair.clientRecord(try pair.client.startWithPsk(&pair.client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } }));
    try pair.clientRecord(try pair.client.sendEarlyData("early", &pair.client_out));
    try testing.expectEqual(.need_output, try pair.server.next());
    try pair.output(1);
    const hello = (try pair.client_rb.next()).?;
    _ = try pair.client.handleRecord(hello, &pair.client_out);
    try testing.expectEqual(.need_output, try pair.server.next());
    try pair.output(1);
    while (try pair.client_rb.next()) |record| {
        switch (try pair.client.handleRecord(record, &pair.client_out)) {
            .write => |bytes| pair.client_pending = bytes,
            .none => {},
            else => return error.UnexpectedEvent,
        }
    }
    try testing.expectEqualStrings("early", (try pair.server.next()).early_data);
    try testing.expect(!pair.server.isConnected());
    try testing.expectEqual(@as(usize, 0), pair.server.receiveBuffer().len);
    pair.server.consumeApplication(2);
    try testing.expectEqualStrings("rly", (try pair.server.next()).early_data);
    pair.server.consumeApplication(3);
    try pair.finishHandshake(1, null);
    try testing.expect(pair.server.isConnected());
}

// RFC 8446 §5.1. ClientHello can span records, including its handshake header.
test "handshake: ClientHello header and body reassemble across records" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    const hello = try pair.client.start(&pair.client_out);
    const header = try frame.parseHeader(hello);
    const body = hello[frame.header_len..][0..header.length()];
    var fragment: [frame.max_wire_record_len]u8 = undefined;
    const split: u16 = 2;
    const first: frame.Header = .init(.handshake, split);
    first.write(fragment[0..frame.header_len]);
    @memcpy(fragment[frame.header_len..][0..split], body[0..split]);
    try pair.input(fragment[0 .. frame.header_len + split]);
    try testing.expectEqual(.progress, try pair.server.next());
    try testing.expectEqual(.need_input, try pair.server.next());
    const remaining = body[split..];
    const second: frame.Header = .init(.handshake, @intCast(remaining.len));
    second.write(fragment[0..frame.header_len]);
    @memcpy(fragment[frame.header_len..][0..remaining.len], remaining);
    try pair.input(fragment[0 .. frame.header_len + remaining.len]);
    pair.client.completeWrite();
    try testing.expectEqual(.need_output, try pair.server.next());
    try pair.finishHandshake(1, null);
    try testing.expect(pair.server.isConnected());
}

// A dialer that wants to stop must not wait out a black-holed handshake.
test "handshake: a cancel hook ends a read that never completes" {
    const io = testing.io;
    var address: Io.net.IpAddress = try .parseLiteral("127.0.0.1:0");
    var listener = try address.listen(io, .{ .mode = .stream, .reuse_address = true });
    defer listener.deinit(io);
    address.setPort(listener.socket.address.getPort());

    // The listener never accepts, so the kernel completes the TCP connect and
    // the client's only read waits for a ServerHello that never comes. With no
    // deadline, only the cancel hook can end it.
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var state: CancelState = .{ .io = io, .after_ns = 200 * std.time.ns_per_ms };
    state.start = Io.Clock.awake.now(io).nanoseconds;
    var client: SocketClient = undefined;
    try testing.expectError(error.Canceled, client.init(testing.allocator, io, stream, .{
        .host_name = "127.0.0.1",
        .now_sec = 1_798_761_600,
        .insecure_no_chain_anchor = true,
        .cancel = .{ .context = &state, .shouldCancel = CancelState.shouldCancel },
    }));
    client.deinit();

    const elapsed = Io.Clock.awake.now(io).nanoseconds - state.start;
    try testing.expect(elapsed < 500 * std.time.ns_per_ms);
    // At least one poll happened after the read began; without it the read
    // would have run to the deadline or forever.
    try testing.expect(state.calls >= 2);
}

test "handshake: a real deadline still expires while the cancel hook polls" {
    const io = testing.io;
    var address: Io.net.IpAddress = try .parseLiteral("127.0.0.1:0");
    var listener = try address.listen(io, .{ .mode = .stream, .reuse_address = true });
    defer listener.deinit(io);
    address.setPort(listener.socket.address.getPort());

    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var state: CancelState = .{ .io = io, .after_ns = std.math.maxInt(i96) };
    state.start = Io.Clock.awake.now(io).nanoseconds;
    var client: SocketClient = undefined;
    try testing.expectError(error.TimedOut, client.init(testing.allocator, io, stream, .{
        .host_name = "127.0.0.1",
        .now_sec = 1_798_761_600,
        .insecure_no_chain_anchor = true,
        .deadline_ns = state.start + 300 * std.time.ns_per_ms,
        .cancel = .{ .context = &state, .shouldCancel = CancelState.shouldCancel },
    }));
    defer client.deinit();
    try testing.expect(client.expired());
    // The polls ran, and the deadline still ended the handshake.
    try testing.expect(state.calls >= 2);

    const elapsed = Io.Clock.awake.now(io).nanoseconds - state.start;
    try testing.expect(elapsed >= 300 * std.time.ns_per_ms);
    try testing.expect(elapsed < 800 * std.time.ns_per_ms);
}

test "handshake: a cancel hook that says stop before any I/O never writes" {
    const io = testing.io;
    var address: Io.net.IpAddress = try .parseLiteral("127.0.0.1:0");
    var listener = try address.listen(io, .{ .mode = .stream, .reuse_address = true });
    defer listener.deinit(io);
    address.setPort(listener.socket.address.getPort());

    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var state: CancelState = .{ .io = io, .after_ns = 0 };
    state.start = Io.Clock.awake.now(io).nanoseconds;
    var client: SocketClient = undefined;
    try testing.expectError(error.Canceled, client.init(testing.allocator, io, stream, .{
        .host_name = "127.0.0.1",
        .now_sec = 1_798_761_600,
        .insecure_no_chain_anchor = true,
        .cancel = .{ .context = &state, .shouldCancel = CancelState.shouldCancel },
    }));
    client.deinit();
    try testing.expectEqual(@as(usize, 1), state.calls);
}

const CancelState = struct {
    io: Io,
    start: i96 = 0,
    after_ns: i96,
    calls: usize = 0,

    fn shouldCancel(context: *anyopaque) bool {
        const self: *CancelState = @ptrCast(@alignCast(context));
        self.calls += 1;
        const now = Io.Clock.awake.now(self.io).nanoseconds;
        return now - self.start >= self.after_ns;
    }
};

// RFC 7301 §3.2. ALPN rejection and absence are distinct negotiation results.
test "ALPN: reject disjoint lists, expose absence for the caller to reject" {
    var rejected: Pair = undefined;
    try rejected.init(&suites);
    defer rejected.deinit();
    rejected.client.deinit();
    try rejected.initClientWithAlpn(&.{"other"});
    try testing.expectError(error.NoApplicationProtocol, rejected.handshake(7, null));
    const wire = rejected.server.sendBuffer();
    const failure = try tls.alert.parse(wire[frame.header_len..]);
    try testing.expectEqual(.no_application_protocol, failure.description);
    try testing.expectEqual(@as(?[]const u8, null), rejected.server.selectedAlpn());

    var absent: Pair = undefined;
    try absent.init(&suites);
    defer absent.deinit();
    absent.client.deinit();
    try absent.initClientWithAlpn(&.{});
    try absent.handshake(7, null);
    try testing.expect(absent.server.isConnected());
    try testing.expectEqual(@as(?[]const u8, null), absent.server.selectedAlpn());
}

// RFC 8446 §5.1, §5.2. A pending TX record must not block independent RX.
test "application data: partial consumption pins plaintext and partial sends pin ciphertext" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    try testing.expectEqual(@as(usize, 8), try pair.server.write("outgoing"));
    const original = pair.server.sendBuffer();
    pair.server.sent(0);
    try testing.expectEqualSlices(u8, original, pair.server.sendBuffer());
    try testing.expectError(error.WouldBlock, pair.server.write("blocked"));
    try testing.expectError(error.WouldBlock, pair.server.closeWrite());
    try pair.clientRecord(try pair.client.sendApplicationData("incoming", &pair.client_out));
    try testing.expectEqualStrings("incoming", (try pair.server.next()).application_data);
    try testing.expectEqual(@as(usize, 0), pair.server.receiveBuffer().len);
    pair.server.consumeApplication(2);
    try testing.expectEqualStrings("coming", (try pair.server.next()).application_data);
    try testing.expectEqualSlices(u8, original, pair.server.sendBuffer());
    try pair.applicationOutput("outgoing");
    try testing.expectEqualStrings("coming", (try pair.server.next()).application_data);
    pair.server.consumeApplication(6);
    try testing.expect(pair.server.receiveBuffer().len != 0);
    try testing.expectEqual(.need_input, try pair.server.next());
}

// RFC 8446 §5.1. One input fill can carry several records, including empty ones.
test "application data: coalesced records and zero-length fragments" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(frame.max_wire_record_len, null);
    for ([_][]const u8{ "", "one", "two" }) |plain| {
        try pair.clientRecord(try pair.client.sendApplicationData(plain, &pair.client_out));
    }
    try testing.expectEqual(.progress, try pair.server.next());
    try testing.expectEqualStrings("one", (try pair.server.next()).application_data);
    pair.server.consumeApplication(3);
    try testing.expectEqualStrings("two", (try pair.server.next()).application_data);
    pair.server.consumeApplication(3);
    try testing.expectEqual(.need_input, try pair.server.next());
}

// RFC 8446 §5.1. A plaintext fragment cannot exceed 2^14 bytes.
test "write: one record is the output budget" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(frame.max_wire_record_len, null);
    const large: [frame.max_plaintext_len + 1]u8 = @splat(0x42);
    try testing.expectEqual(@as(usize, frame.max_plaintext_len), try pair.server.write(&large));
    try testing.expectError(
        error.WouldBlock,
        pair.server.write(large[frame.max_plaintext_len..]),
    );
    try pair.applicationOutput(large[0..frame.max_plaintext_len]);
    try testing.expectEqual(@as(usize, 1), try pair.server.write(large[frame.max_plaintext_len..]));
    try pair.applicationOutput(large[frame.max_plaintext_len..]);
}

// RFC 8449 §4 — the wrapper accepts only the negotiated application fragment,
// including after the handshake engine moves into EstablishedSession.
test "record_size_limit: write clamps to the negotiated outbound fragment" {
    var pair: Pair = undefined;
    try pair.initRecordLimit(512);
    defer pair.deinit();
    try pair.handshake(7, null);

    const plaintext: [512]u8 = @splat(0x42);
    try testing.expectEqual(@as(usize, 511), try pair.server.write(&plaintext));
    try pair.applicationOutput(plaintext[0..511]);
    try testing.expectEqual(@as(usize, 1), try pair.server.write(plaintext[511..]));
    try pair.applicationOutput(plaintext[511..]);
}

const SmallWriteMode = enum { permanent, transient };

fn exerciseSmallWrites(pair: *Pair, mode: SmallWriteMode, scratch: []u8) !void {
    const plaintext: [4 * frame.max_plaintext_len]u8 = @splat(0x6c);
    var offset: usize = 0;
    while (offset < plaintext.len) {
        const n = switch (mode) {
            .permanent => try pair.server.write(plaintext[offset..]),
            .transient => try pair.server.writeWithScratch(plaintext[offset..], scratch),
        };
        try testing.expect(n > 0);
        try testing.expect(n <= 8192 - tls.RecordLayer.overhead);
        try pair.applicationOutput(plaintext[offset..][0..n]);
        offset += n;
    }
    try testing.expectEqual(plaintext.len, offset);
}

// RFC 8446 §5.1, §5.2 — an 8 KiB permanent or transient output buffer fragments
// a 64 KiB stream into bounded records without a full-record allocation.
test "write: 8 KiB permanent and transient scratch carry 64 KiB" {
    var permanent: Pair = undefined;
    try permanent.initSmall(null, permanent.out[0..8192]);
    defer permanent.deinit();
    try permanent.handshake(7, null);
    try exerciseSmallWrites(&permanent, .permanent, &.{});

    var transient: Pair = undefined;
    try transient.initSmall(null, &.{});
    defer transient.deinit();
    try transient.handshake(7, null);
    var scratch: [8192]u8 = undefined;
    try exerciseSmallWrites(&transient, .transient, &scratch);
    try testing.expectError(error.BufferTooShort, transient.server.write("no permanent buffer"));
}

// RFC 8446 §4, §5.1 — a closed server has released its session; canDetachBuffers
// must report false after deinit in both lifecycle phases, never detaching a
// tombstoned slot's storage.
test "buffers: canDetachBuffers is false after deinit mid-handshake and established" {
    var mid: Pair = undefined;
    try mid.init(&suites);
    defer mid.deinit();
    try testing.expectEqual(.need_input, try mid.server.next());
    mid.server.deinit();
    try testing.expect(!mid.server.canDetachBuffers());

    var established: Pair = undefined;
    try established.init(&suites);
    defer established.deinit();
    try established.handshake(7, null);
    try testing.expectEqual(.need_input, try established.server.next());
    try testing.expect(established.server.canDetachBuffers());
    established.server.deinit();
    try testing.expect(!established.server.canDetachBuffers());
}

// RFC 8446 §4.6.3, §5.1 — idle slots release all caller storage and later
// resume with smaller buffers; inline control storage carries KeyUpdate.
test "buffers: detach idle, reject pinned detach, and reattach 8 KiB storage" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    _ = try pair.server.write("pending");
    try testing.expect(!pair.server.canDetachBuffers());
    try pair.applicationOutput("pending");
    try pair.clientRecord(try pair.client.sendApplicationData("borrowed", &pair.client_out));
    try testing.expectEqualStrings("borrowed", (try pair.server.next()).application_data);
    try testing.expect(!pair.server.canDetachBuffers());
    pair.server.consumeApplication("borrowed".len);

    try testing.expect(pair.server.canDetachBuffers());
    const detached = pair.server.detachBuffers();
    try testing.expectEqual(tls.RecordBuffer.min_storage, detached.record.len);
    try testing.expectEqual(frame.max_wire_record_len, detached.out.len);
    try testing.expectEqual(@as(usize, 0), pair.server.records.storage.len);
    try testing.expectEqual(@as(usize, 0), pair.server.out.len);
    try pair.server.attachBuffers(.{ .record = pair.record[0..8192], .out = pair.out[0..8192] });
    _ = try pair.server.write("after attach");
    try pair.applicationOutput("after attach");
    const update = try pair.client.sendKeyUpdate(&pair.client_out, .update_requested);
    try pair.clientRecord(update);
    try testing.expectEqual(.update_requested, (try pair.server.next()).key_update);
    try testing.expectEqual(.need_output, try pair.server.next());
    try pair.output(1);
    const response = try pair.client.receiveRecord((try pair.client_rb.next()).?);
    try testing.expectEqual(.update_not_requested, response.key_update);
}

fn receiveLargeApplication(pair: *Pair, wire: []const u8, expected: []const u8) !void {
    var offset = try pair.inputAvailable(wire);
    try testing.expectEqual(@as(usize, 8192), offset);
    try testing.expectEqual(.progress, try pair.server.next());
    try testing.expect(pair.server.overflow != null);
    offset += try pair.inputAvailable(wire[offset..]);
    try testing.expectEqual(wire.len, offset);
    pair.client.completeWrite();
    try testing.expectEqualStrings(expected, (try pair.server.next()).application_data);
    try testing.expectEqual(@as(usize, 0), pair.server.receiveBuffer().len);
}

// RFC 8446 §5.1, §5.2 — a legal 16 KiB application record uses one pooled
// contiguous slot, stays pinned for borrowed plaintext, then frees immediately.
test "overflow pool: 16 KiB application record releases and reuses one slot" {
    var slots: [1]Server.OverflowSlot = undefined;
    var pool: Server.OverflowPool = .init(&slots);
    var first: Pair = undefined;
    try first.initSmall(&pool, first.out[0..8192]);
    defer first.deinit();
    try first.handshake(7, null);
    var second: Pair = undefined;
    try second.initSmall(&pool, second.out[0..8192]);
    defer second.deinit();
    try second.handshake(7, null);

    const plaintext: [frame.max_plaintext_len]u8 = @splat(0x91);
    const first_wire = try first.client.sendApplicationData(&plaintext, &first.client_out);
    try receiveLargeApplication(&first, first_wire, &plaintext);
    try testing.expectEqual(.in_use, slots[0].state);
    first.server.consumeApplication(100);
    try testing.expectEqual(.in_use, slots[0].state);
    first.server.consumeApplication(plaintext.len - 100);
    try testing.expectEqual(.free, slots[0].state);

    const second_wire = try second.client.sendApplicationData(&plaintext, &second.client_out);
    try receiveLargeApplication(&second, second_wire, &plaintext);
    try testing.expectEqual(.in_use, slots[0].state);
    second.server.consumeApplication(plaintext.len);
    try testing.expectEqual(.free, slots[0].state);
}

// Teardown drops borrowed plaintext before releasing its overflow slot, and
// repeated teardown cannot double-release the slot back into the pool.
test "deinit: borrowed overflow plaintext releases once and permits reuse" {
    var slots: [1]Server.OverflowSlot = undefined;
    var pool: Server.OverflowPool = .init(&slots);
    var first: Pair = undefined;
    try first.initSmall(&pool, first.out[0..8192]);
    defer first.deinit();
    try first.handshake(7, null);
    var second: Pair = undefined;
    try second.initSmall(&pool, second.out[0..8192]);
    defer second.deinit();
    try second.handshake(7, null);

    const plaintext: [frame.max_plaintext_len]u8 = @splat(0x6d);
    const first_wire = try first.client.sendApplicationData(&plaintext, &first.client_out);
    try receiveLargeApplication(&first, first_wire, &plaintext);
    try testing.expectEqual(.in_use, slots[0].state);
    first.server.deinit();
    try testing.expectEqual(.free, slots[0].state);
    first.server.deinit();
    try testing.expectEqual(.free, slots[0].state);

    const second_wire = try second.client.sendApplicationData(&plaintext, &second.client_out);
    try receiveLargeApplication(&second, second_wire, &plaintext);
    try testing.expectEqual(.in_use, slots[0].state);
    second.server.consumeApplication(plaintext.len);
    try testing.expectEqual(.free, slots[0].state);
}

// RFC 8446 §5.1 — pool exhaustion is backpressure, not loss or connection
// failure; the waiting prefix resumes after the busy connection consumes data.
test "overflow pool: exhausted slot preserves a second connection's prefix" {
    var slots: [1]Server.OverflowSlot = undefined;
    var pool: Server.OverflowPool = .init(&slots);
    var busy: Pair = undefined;
    try busy.initSmall(&pool, busy.out[0..8192]);
    defer busy.deinit();
    try busy.handshake(7, null);
    var waiting: Pair = undefined;
    try waiting.initSmall(&pool, waiting.out[0..8192]);
    defer waiting.deinit();
    try waiting.handshake(7, null);
    const plaintext: [frame.max_plaintext_len]u8 = @splat(0x37);

    const busy_wire = try busy.client.sendApplicationData(&plaintext, &busy.client_out);
    _ = try busy.inputAvailable(busy_wire);
    try testing.expectEqual(.progress, try busy.server.next());
    const waiting_wire = try waiting.client.sendApplicationData(&plaintext, &waiting.client_out);
    _ = try waiting.inputAvailable(waiting_wire);
    try testing.expectEqual(.need_overflow_buffer, try waiting.server.next());
    try testing.expectEqual(@as(usize, 8192), waiting.server.records.bufferedBytes().len);

    _ = try busy.inputAvailable(busy_wire[8192..]);
    busy.client.completeWrite();
    try testing.expectEqualStrings(&plaintext, (try busy.server.next()).application_data);
    busy.server.consumeApplication(plaintext.len);
    try testing.expectEqual(.free, slots[0].state);
    try testing.expectEqual(.progress, try waiting.server.next());
    _ = try waiting.inputAvailable(waiting_wire[8192..]);
    waiting.client.completeWrite();
    try testing.expectEqualStrings(&plaintext, (try waiting.server.next()).application_data);
    waiting.server.consumeApplication(plaintext.len);
}

// RFC 8446 §5.1 — a 5-byte header declaring a record larger than the ring
// must not acquire a shared overflow slot before the peer has filled the
// ring; otherwise an unauthenticated header-only peer pins pool capacity.
test "overflow pool: header-only peer does not acquire a slot until the ring is full" {
    var slots: [1]Server.OverflowSlot = undefined;
    var pool: Server.OverflowPool = .init(&slots);
    var stalled: Pair = undefined;
    try stalled.initSmall(&pool, stalled.out[0..8192]);
    defer stalled.deinit();

    // A handshake record header with a 16 KiB body: legal, larger than the ring.
    const header = [_]u8{ 0x16, 0x03, 0x03, 0x40, 0x00 };
    try stalled.input(&header);
    try testing.expectEqual(.need_input, try stalled.server.next());
    try testing.expectEqual(.free, slots[0].state);
    try testing.expect(stalled.server.overflow == null);

    // While the header-only peer holds nothing, an established connection can
    // still use the pool's only slot for a large application record.
    var active: Pair = undefined;
    try active.initSmall(&pool, active.out[0..8192]);
    defer active.deinit();
    try active.handshake(7, null);
    const plaintext: [frame.max_plaintext_len]u8 = @splat(0x5c);
    const wire = try active.client.sendApplicationData(&plaintext, &active.client_out);
    try receiveLargeApplication(&active, wire, &plaintext);
    active.server.consumeApplication(plaintext.len);
    try testing.expectEqual(.free, slots[0].state);

    // Once the stalled peer does fill the small ring, it may acquire the slot.
    var filler: [8192]u8 = @splat(0);
    const taken = try stalled.inputAvailable(&filler);
    try testing.expectEqual(@as(usize, 8192 - header.len), taken);
    try testing.expectEqual(.progress, try stalled.server.next());
    try testing.expectEqual(.in_use, slots[0].state);
    try testing.expect(stalled.server.overflow != null);
    // Teardown releases it.
    stalled.server.deinit();
    try testing.expectEqual(.free, slots[0].state);
}

// RFC 8446 §5.1 — EOF while waiting for an oversized record body must latch
// as UnexpectedEof, with or without an overflow pool, instead of need_input.
test "overflow pool: EOF during oversized header wait returns UnexpectedEof" {
    const header = [_]u8{ 0x16, 0x03, 0x03, 0x40, 0x00 };

    var slots: [1]Server.OverflowSlot = undefined;
    var pool: Server.OverflowPool = .init(&slots);
    var with_pool: Pair = undefined;
    try with_pool.initSmall(&pool, with_pool.out[0..8192]);
    defer with_pool.deinit();
    try with_pool.input(&header);
    try testing.expectEqual(.need_input, try with_pool.server.next());
    with_pool.server.endInput();
    try testing.expectError(error.UnexpectedEof, with_pool.server.next());
    try testing.expectError(error.UnexpectedEof, with_pool.server.next());

    var no_pool: Pair = undefined;
    try no_pool.initSmall(null, no_pool.out[0..8192]);
    defer no_pool.deinit();
    try no_pool.input(&header);
    try testing.expectEqual(.need_input, try no_pool.server.next());
    no_pool.server.endInput();
    try testing.expectError(error.UnexpectedEof, no_pool.server.next());
    try testing.expectError(error.UnexpectedEof, no_pool.server.next());
}

// RFC 8446 §4.1.2, §4.2.11, §5.1 — the overflow slow path also covers a large
// initial ClientHello before handshake keys exist; an unknown PSK falls back.
test "overflow pool: large ClientHello completes on an 8 KiB ring" {
    var slots: [1]Server.OverflowSlot = undefined;
    var pool: Server.OverflowPool = .init(&slots);
    var pair: Pair = undefined;
    try pair.initSmall(&pool, pair.out[0..8192]);
    defer pair.deinit();
    // Sized to stay inside one record with the default X25519MLKEM768 share
    // (a 1216-byte key_exchange, 1222 bytes of extra record) while still
    // overrunning the 8 KiB ring.
    const identity: [14000]u8 = @splat(0x61);
    const psk: [32]u8 = @splat(0x42);
    const hello = try pair.client.startWithPsk(&pair.client_out, .{ .external = .{
        .identity = &identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    try testing.expect(hello.len > 8192);
    _ = try pair.inputAvailable(hello);
    try testing.expectEqual(.progress, try pair.server.next());
    _ = try pair.inputAvailable(hello[8192..]);
    pair.client.completeWrite();
    pair.client_pending = &.{};
    try testing.expectEqual(.need_output, try pair.server.next());
    try testing.expectEqual(.free, slots[0].state);
    try pair.finishHandshake(1, null);
    try testing.expect(pair.server.isConnected());
}

// RFC 8446 §4.6.3, §7.2. A required response precedes the next application record.
test "KeyUpdate: RX overlaps old TX, response precedes new application data" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    _ = try pair.server.write("old epoch");
    const old_wire = pair.server.sendBuffer();
    const request = try pair.client.sendKeyUpdate(&pair.client_out, .update_requested);
    try pair.clientRecord(request);
    try testing.expectEqual(.update_requested, (try pair.server.next()).key_update);
    try testing.expectEqualSlices(u8, old_wire, pair.server.sendBuffer());
    try testing.expectError(error.WouldBlock, pair.server.write("new epoch"));
    try pair.applicationOutput("old epoch");
    // Even after the unrelated output drains, the response obligation remains.
    try testing.expectError(error.WouldBlock, pair.server.write("new epoch"));
    try testing.expectEqual(.need_output, try pair.server.next());
    try pair.output(1);
    const update = (try pair.client_rb.next()).?;
    const response = try pair.client.receiveRecord(update);
    try testing.expectEqual(.update_not_requested, response.key_update);
    _ = try pair.server.write("new epoch");
    try pair.applicationOutput("new epoch");
    try pair.clientRecord(try pair.client.sendApplicationData("new RX epoch", &pair.client_out));
    try testing.expectEqualStrings("new RX epoch", (try pair.server.next()).application_data);
}

// RFC 8446 §4.6.3. Borrowed input cannot block the TX response that releases a write.
test "KeyUpdate: response progresses while application plaintext stays borrowed" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    _ = try pair.server.write("old epoch");
    const request = try pair.client.sendKeyUpdate(&pair.client_out, .update_requested);
    try pair.clientRecord(request);
    try testing.expectEqual(.update_requested, (try pair.server.next()).key_update);
    try pair.clientRecord(try pair.client.sendApplicationData("echo", &pair.client_out));
    try testing.expectEqualStrings("echo", (try pair.server.next()).application_data);
    try testing.expectError(error.WouldBlock, pair.server.write("echo"));
    try pair.applicationOutput("old epoch");
    try testing.expectEqual(.need_output, try pair.server.next());
    try testing.expectEqual(@as(usize, 0), pair.server.receiveBuffer().len);
    try pair.output(1);
    const update = (try pair.client_rb.next()).?;
    const response = try pair.client.receiveRecord(update);
    try testing.expectEqual(.update_not_requested, response.key_update);
    const borrowed = (try pair.server.next()).application_data;
    try testing.expectEqualStrings("echo", borrowed);
    const n = try pair.server.write(borrowed);
    pair.server.consumeApplication(n);
    try pair.applicationOutput("echo");
}

// RFC 8446 §6.1. close_notify closes one direction, not both.
test "close_notify: peer half-close, final response, and local close under backpressure" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    try pair.clientRecord(try pair.client.sendAlert(.close_notify, &pair.client_out));
    try testing.expectEqual(.close_notify, try pair.server.next());
    try testing.expectEqual(.closed, try pair.server.next());
    try testing.expectEqual(@as(usize, 0), pair.server.receiveBuffer().len);
    _ = try pair.server.write("final response");
    try testing.expectError(error.WouldBlock, pair.server.closeWrite());
    try pair.applicationOutput("final response");
    try pair.server.closeWrite();
    try pair.server.closeWrite();
    try testing.expectError(error.Closed, pair.server.write("too late"));
    try pair.output(1);
    try testing.expectEqual(.closed, try pair.client.receiveRecord((try pair.client_rb.next()).?));
    pair.server.endInput();
    try testing.expectEqual(.closed, try pair.server.next());
}

// RFC 8446 §6.1. EOF cannot authenticate a stream or discard buffered plaintext.
test "EOF: drain plaintext before reporting truncation, including partial records" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    try pair.clientRecord(try pair.client.sendApplicationData("last data", &pair.client_out));
    try pair.input(&.{ 23, 3, 3, 0, 20, 0xaa });
    pair.server.endInput();
    try testing.expectEqualStrings("last data", (try pair.server.next()).application_data);
    pair.server.consumeApplication(9);
    try testing.expectError(error.UnexpectedEof, pair.server.next());
    try testing.expectError(error.UnexpectedEof, pair.server.next());
    try testing.expectError(error.UnexpectedEof, pair.server.write("no retry"));
    try testing.expectEqual(@as(usize, 0), pair.server.receiveBuffer().len);
}

// RFC 8446 §4.4.4, §6.1. A partial handshake plus FIN is not a connection.
test "EOF: handshake truncation is terminal" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.input(&.{22});
    pair.server.endInput();
    try testing.expectError(error.UnexpectedEof, pair.server.next());
    try testing.expect(!pair.server.isConnected());
    try testing.expectEqual(@as(usize, 0), pair.server.sendBuffer().len);
}

// RFC 8446 §6.2. A peer error alert aborts without a response alert.
test "peer alert: preserve exact alert and do not answer" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    _ = try pair.server.write("must not reach an aborted peer");
    try pair.clientRecord(try pair.client.sendAlert(.access_denied, &pair.client_out));
    try testing.expectError(error.PeerAlert, pair.server.next());
    try testing.expectEqual(.access_denied, pair.server.lastPeerAlert().?.description);
    try testing.expectEqual(@as(usize, 0), pair.server.sendBuffer().len);
    try testing.expectError(error.PeerAlert, pair.server.next());
}

// RFC 8446 §5.2, §6.2. Authentication failure terminates the epoch permanently.
test "fatal alert: retain pending wire bytes, then send bad_record_mac and never retry RX" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.handshake(7, null);
    _ = try pair.server.write("already queued");
    const record = try pair.client.sendApplicationData("tamper", &pair.client_out);
    pair.client_out[record.len - 1] ^= 1;
    try pair.clientRecord(record);
    try testing.expectError(error.AuthenticationFailed, pair.server.next());
    try pair.applicationOutput("already queued");
    try testing.expectError(error.AuthenticationFailed, pair.server.next());
    try pair.output(1);
    const fatal_record = (try pair.client_rb.next()).?;
    try testing.expectError(error.PeerAlert, pair.client.receiveRecord(fatal_record));
    try testing.expectEqual(.bad_record_mac, pair.client.lastPeerAlert().?.description);
    try testing.expectError(error.AuthenticationFailed, pair.server.next());
    try testing.expectEqual(@as(usize, 0), pair.server.sendBuffer().len);
}

// RFC 8446 §5.1, §6.2. Reject oversized records from the header alone.
test "oversized header: queue record_overflow without waiting for the body" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    try pair.input(&.{ 22, 3, 3, 0xff, 0xff });
    try testing.expectError(error.RecordTooLarge, pair.server.next());
    const wire = pair.server.sendBuffer();
    try testing.expectEqual(@as(usize, frame.header_len + 2), wire.len);
    const overflow_alert = try tls.alert.parse(wire[frame.header_len..]);
    try testing.expectEqual(.record_overflow, overflow_alert.description);
    try testing.expectError(error.RecordTooLarge, pair.server.next());
}

// Buffer admission is a local contract, independent of peer input.
test "init: reject short buffers and absent credentials without resources" {
    var pair: Pair = undefined;
    try pair.init(&suites);
    defer pair.deinit();
    var server: Server = undefined;
    var keys: tls.ServerHandshake.KeyPairs = try .init(try .generate());
    defer keys.secureZero();
    var options: Server.Options = .{ .handshake = .{
        .credentials = .{ .single = try .init(.singleCert(cert), pair.key.?.signer()) },
    } };
    var scratch: Server.HandshakeScratch = .init;
    const config: tls.ServerHandshake.Config = .{
        .keypairs = keys,
        .random = .init(@splat(0x19)),
    };
    try testing.expectError(error.BufferTooSmall, server.init(
        &options,
        &scratch,
        config,
        .{ .record = &.{}, .out = &pair.out },
    ));
    try testing.expectError(error.BufferTooSmall, server.init(
        &options,
        &scratch,
        config,
        .{ .record = &pair.record, .out = pair.out[0..1] },
    ));
    try server.init(
        &options,
        &scratch,
        config,
        .{ .record = pair.record[0..8192], .out = &.{} },
    );
    server.deinit();
    options.handshake.credentials = .none;
    try testing.expectError(error.MissingCredentials, server.init(
        &options,
        &scratch,
        config,
        .{ .record = &pair.record, .out = &pair.out },
    ));
}

// Teardown releases the engine exactly once and never treats borrowed storage as owned.
test "deinit: idempotent before and after handshake, borrowed storage stays caller-owned" {
    for ([_]Server.State{ .handshaking, .connected }) |state| {
        var pair: Pair = undefined;
        try pair.init(&suites);
        defer pair.deinit();
        @memset(&pair.record, 0x9b);
        if (state == .connected) try pair.handshake(7, null);
        const record_copy = pair.record;
        pair.server.deinit();
        pair.server.deinit();
        try testing.expectEqualSlices(u8, &record_copy, &pair.record);
        try testing.expectError(error.Closed, pair.server.next());
        try testing.expectEqual(@as(usize, 0), pair.server.receiveBuffer().len);
    }
}

// --- Trust anchors from PEM bytes -------------------------------------------
const Certificate = std.crypto.Certificate;
const anchor_time = fixtures.key_capacity_time;

/// Base64 one DER certificate into `out` as a wrapped PEM block.
fn encodePem(out: []u8, der: []const u8) ![]const u8 {
    const head = "-----BEGIN CERTIFICATE-----\n";
    const tail = "-----END CERTIFICATE-----\n";
    var b64: [16384]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&b64, der);
    const rows = encoded.len / 64 + 1;
    if (out.len < head.len + encoded.len + rows + tail.len) return error.NoSpaceLeft;

    @memcpy(out[0..head.len], head);
    var n: usize = head.len;
    // Wrap at 64 columns so the decoder's ignored whitespace is exercised.
    var i: usize = 0;
    while (i < encoded.len) : (i += 64) {
        const end = @min(i + 64, encoded.len);
        @memcpy(out[n..][0 .. end - i], encoded[i..end]);
        n += end - i;
        out[n] = '\n';
        n += 1;
    }
    @memcpy(out[n..][0..tail.len], tail);
    n += tail.len;
    return out[0..n];
}

fn anchoredBundle(pem: []const u8, now_sec: i64) !Certificate.Bundle {
    var bundle: Certificate.Bundle = .empty;
    errdefer bundle.deinit(testing.allocator);
    try testing.expectEqual(1, try anchors.addCertsFromPemBytes(
        &bundle,
        testing.allocator,
        pem,
        now_sec,
    ));
    return bundle;
}

fn derSequence(out: []u8, parts: []const []const u8) ![]const u8 {
    assert(parts.len <= 3);
    var length: usize = 0;
    for (parts) |part| length += part.len;
    assert(length <= std.math.maxInt(u16));
    var writer: Io.Writer = .fixed(out);
    try writer.writeByte(0x30);
    if (length < 0x80) {
        try writer.writeByte(@intCast(length));
    } else if (length <= std.math.maxInt(u8)) {
        try writer.writeByte(0x81);
        try writer.writeByte(@intCast(length));
    } else {
        try writer.writeByte(0x82);
        try writer.writeByte(@intCast(length >> 8));
        try writer.writeByte(@truncate(length));
    }
    for (parts) |part| try writer.writeAll(part);
    return writer.buffered();
}

test "anchors: an empty signature BIT STRING returns InvalidCertificateDer" {
    const source = &fixtures.key_capacity_root_der;
    const outer = try Certificate.der.Element.parse(source, 0);
    const tbs = try Certificate.der.Element.parse(source, outer.slice.start);
    const algorithm = try Certificate.der.Element.parse(source, tbs.slice.end);
    var der_buf: [8192]u8 = undefined;
    const malformed = try derSequence(&der_buf, &.{
        source[outer.slice.start..algorithm.slice.end],
        "\x03\x00",
    });
    var pem_buf: [16384]u8 = undefined;
    const pem = try encodePem(&pem_buf, malformed);
    try testing.expectError(error.InvalidCertificateDer, anchors.build(
        testing.allocator,
        pem,
        anchor_time,
    ));
}

test "anchors: empty mandatory nested fields return InvalidCertificateDer" {
    const source = &fixtures.key_capacity_root_der;
    const outer = try Certificate.der.Element.parse(source, 0);
    const tbs = try Certificate.der.Element.parse(source, outer.slice.start);
    const algorithm = try Certificate.der.Element.parse(source, tbs.slice.end);
    var der_buf: [8192]u8 = undefined;
    var tbs_buf: [8192]u8 = undefined;
    var pem_buf: [16384]u8 = undefined;
    const empty_algorithm = try derSequence(&der_buf, &.{
        source[outer.slice.start..tbs.slice.end],
        "\x30\x00",
        source[algorithm.slice.end..outer.slice.end],
    });
    try testing.expectError(error.InvalidCertificateDer, anchors.build(
        testing.allocator,
        try encodePem(&pem_buf, empty_algorithm),
        anchor_time,
    ));
    try testing.expectEqual(@as(u8, 0xa0), source[tbs.slice.start]);
    for ([_]usize{ 4, 6 }) |field_index| {
        var offset = tbs.slice.start;
        for (0..field_index) |_| {
            const child = try Certificate.der.Element.parse(source, offset);
            offset = child.slice.end;
        }
        const field = try Certificate.der.Element.parse(source, offset);
        const changed_tbs = try derSequence(&tbs_buf, &.{
            source[tbs.slice.start..offset],
            "\x30\x00",
            source[field.slice.end..tbs.slice.end],
        });
        const malformed = try derSequence(&der_buf, &.{
            changed_tbs,
            source[tbs.slice.end..outer.slice.end],
        });
        try testing.expectError(error.InvalidCertificateDer, anchors.build(
            testing.allocator,
            try encodePem(&pem_buf, malformed),
            anchor_time,
        ));
    }
}

// RFC 5280 §4.1.2 — an explicit version precedes six mandatory TBS fields.
test "anchors: an explicit version requires seven TBS fields" {
    const der = [_]u8{
        0x30, 0x17, 0x30, 0x0f, 0xa0, 0x03, 0x02, 0x01, 0x02,
        0x05, 0x00, 0x05, 0x00, 0x05, 0x00, 0x05, 0x00, 0x05,
        0x00, 0x30, 0x00, 0x03, 0x02, 0x00, 0x00,
    };
    var pem_buf: [128]u8 = undefined;
    const pem = try encodePem(&pem_buf, &der);
    try testing.expectError(
        error.InvalidCertificateDer,
        anchors.build(testing.allocator, pem, anchor_time),
    );
}

test "anchors: 256 outer certificate fields return InvalidCertificateDer" {
    var der: [528]u8 = undefined;
    @memcpy(der[0..4], &[_]u8{ 0x30, 0x82, 0x02, 0x0c });
    @memcpy(der[4..6], &[_]u8{ 0x30, 0x0c });
    for (0..261) |i| {
        der[6 + 2 * i] = 0x05;
        der[7 + 2 * i] = 0;
    }
    var pem_buf: [800]u8 = undefined;
    const pem = try encodePem(&pem_buf, &der);
    try testing.expectError(
        error.InvalidCertificateDer,
        anchors.build(testing.allocator, pem, anchor_time),
    );
}

test "anchors.build is owned, nonempty, and atomic" {
    var pem_buf: [24576]u8 = undefined;
    const pem = try encodePem(&pem_buf, &fixtures.key_capacity_root_der);
    var bundle = try anchors.build(testing.allocator, pem, anchor_time);
    defer bundle.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), bundle.map.count());
    try testing.expectError(
        error.NoTrustAnchors,
        anchors.build(testing.allocator, "not a certificate", anchor_time),
    );

    var bad_buf: [128]u8 = undefined;
    const bad = try encodePem(&bad_buf, &.{ 0xde, 0xad, 0xbe, 0xef });
    var combined: [32768]u8 = undefined;
    @memcpy(combined[0..pem.len], pem);
    @memcpy(combined[pem.len..][0..bad.len], bad);
    try testing.expectError(
        error.InvalidCertificateDer,
        anchors.build(testing.allocator, combined[0 .. pem.len + bad.len], anchor_time),
    );
}

// RFC 7468 §2, RFC 5280 §6.1 — an anchor supplied as PEM bytes authenticates a
// chain the same way a path-loaded one does, with no filesystem access.
test "anchors: PEM bytes anchor a chain" {
    var pem_buf: [24576]u8 = undefined;
    const pem = try encodePem(&pem_buf, &fixtures.key_capacity_root_der);
    var bundle = try anchoredBundle(pem, anchor_time);
    defer bundle.deinit(testing.allocator);

    var msg_buf: [4096]u8 = undefined;
    const msg = try tls.certificate.encode(&msg_buf, &.{}, &.{
        &fixtures.key_capacity_leaf_der,
        &fixtures.key_capacity_root_der,
    });
    var policy: tls.certificate.Policy = .init;
    policy.bundle = &bundle;
    policy.host_name = "capacity.test";
    policy.now_sec = anchor_time;
    const public_key = try tls.certificate.parse(msg, policy);
    try testing.expect(public_key.len > 0);
}

// RFC 5280 §6.1 — an anchor that did not issue the chain cannot authenticate it.
test "anchors: a different anchor rejects the same chain" {
    var pem_buf: [24576]u8 = undefined;
    const pem = try encodePem(&pem_buf, &fixtures.key_capacity_leaf_der);
    var bundle = try anchoredBundle(pem, anchor_time);
    defer bundle.deinit(testing.allocator);

    var msg_buf: [4096]u8 = undefined;
    const msg = try tls.certificate.encode(&msg_buf, &.{}, &.{
        &fixtures.key_capacity_leaf_der,
        &fixtures.key_capacity_root_der,
    });
    var policy: tls.certificate.Policy = .init;
    policy.bundle = &bundle;
    policy.host_name = "capacity.test";
    policy.now_sec = anchor_time;
    try testing.expectError(error.CertificateIssuerNotFound, tls.certificate.parse(msg, policy));
}

// parseCert skips an expired anchor silently, so the count is the only signal
// that the trust store came up empty.
test "anchors: an expired anchor adds nothing" {
    var pem_buf: [24576]u8 = undefined;
    const pem = try encodePem(&pem_buf, &fixtures.key_capacity_root_der);
    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try testing.expectEqual(0, try anchors.addCertsFromPemBytes(
        &bundle,
        testing.allocator,
        pem,
        4_000_000_000,
    ));
    try testing.expectEqual(@as(usize, 0), bundle.bytes.items.len);
}

test "anchors: no markers, a truncated block, and bad base64" {
    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try testing.expectEqual(0, try anchors.addCertsFromPemBytes(
        &bundle,
        testing.allocator,
        "not a certificate",
        anchor_time,
    ));
    try testing.expectError(error.MissingEndCertificateMarker, anchors.addCertsFromPemBytes(
        &bundle,
        testing.allocator,
        "-----BEGIN CERTIFICATE-----\nMIIB\n",
        anchor_time,
    ));
    try testing.expectError(error.InvalidPemBase64, anchors.addCertsFromPemBytes(
        &bundle,
        testing.allocator,
        "-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n",
        anchor_time,
    ));
}

// A failure on a later block must not invalidate the anchors added before it.
// The error path truncates only the block that failed, and that block never got
// a map entry. Rolling the whole buffer back instead would leave the map
// pointing past the end of `bytes`, which the next lookup slices.
test "anchors: a failed block leaves earlier anchors usable" {
    var pem_buf: [24576]u8 = undefined;
    var bad: [128]u8 = undefined;
    const good = try encodePem(&pem_buf, &fixtures.key_capacity_root_der);
    // Base64 decodes cleanly; the DER is not a certificate, so the failure lands
    // in parseCert rather than in the decoder.
    const garbage_der = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const garbage = try encodePem(&bad, &garbage_der);

    var combined: [32768]u8 = undefined;
    @memcpy(combined[0..good.len], good);
    @memcpy(combined[good.len..][0..garbage.len], garbage);
    const pem = combined[0 .. good.len + garbage.len];

    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    if (anchors.addCertsFromPemBytes(&bundle, testing.allocator, pem, anchor_time)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expectEqual(fixtures.key_capacity_root_der.len, bundle.bytes.items.len);

    var msg_buf: [4096]u8 = undefined;
    const msg = try tls.certificate.encode(&msg_buf, &.{}, &.{
        &fixtures.key_capacity_leaf_der,
        &fixtures.key_capacity_root_der,
    });
    var policy: tls.certificate.Policy = .init;
    policy.bundle = &bundle;
    policy.host_name = "capacity.test";
    policy.now_sec = anchor_time;
    const public_key = try tls.certificate.parse(msg, policy);
    try testing.expect(public_key.len > 0);
}

// --- Client transport ------------------------------------------------------

/// One client transport against one server transport, no socket in between.
const Wire = struct {
    client: TransportClient,
    server: Server,
    key: PrivateKey,
    record: [tls.RecordBuffer.min_storage]u8,
    out: [frame.max_wire_record_len]u8,
    scratch: Server.HandshakeScratch,
    client_record: [tls.RecordBuffer.min_storage]u8,
    client_out: [frame.max_wire_record_len]u8,
    client_reassembly: [64]u8 = undefined,
    client_scratch: TransportClient.HandshakeScratch,

    fn init(self: *Wire) !void {
        return self.initWithIdentity(null);
    }

    fn initWithIdentity(self: *Wire, identity: ?tls.certificate.IdentityPolicy) !void {
        self.key = try .fromP256Scalar(scalar);
        errdefer self.key.deinit();
        try self.client.init(&.{
            .insecure_no_chain_anchor = identity == null,
            .certificate_identity = identity orelse .certificate_authority,
            .host_name = "ztls.server.test",
            .now_sec = 1_790_000_000,
            .alpn = &.{"h2"},
        }, &self.client_scratch, .{
            .keypairs = try .init(try .generate()),
            .host_name = "ztls.server.test",
            .now_sec = 1_790_000_000,
            .random = .init(@splat(0x31)),
            .alpn_protocols = &.{"h2"},
        }, .{
            .record = &self.client_record,
            .out = &self.client_out,
            .reassembly = &self.client_reassembly,
        });
        errdefer self.client.deinit();
        try self.server.init(&.{ .handshake = .{
            .supported_suites = &.{.aes_128_gcm_sha256},
            .alpn_protocols = &.{"h2"},
            .credentials = .{ .single = try .init(.singleCert(cert), self.key.signer()) },
        } }, &self.scratch, .{
            .keypairs = try .init(try .generate()),
            .random = .init(@splat(0x72)),
        }, .{ .record = &self.record, .out = &self.out });
    }

    fn deinit(self: *Wire) void {
        self.server.deinit();
        self.client.deinit();
        self.key.deinit();
        self.* = undefined;
    }

    /// Move every byte each transport is willing to hand over, one record at a time.
    fn move(self: *Wire) void {
        const cw = self.client.sendBuffer();
        if (cw.len != 0) {
            const dest = self.server.receiveBuffer();
            const n = @min(cw.len, dest.len);
            @memcpy(dest[0..n], cw[0..n]);
            self.server.received(n);
            self.client.sent(n);
        }
        const sw = self.server.sendBuffer();
        if (sw.len != 0) {
            const dest = self.client.receiveBuffer();
            const n = @min(sw.len, dest.len);
            @memcpy(dest[0..n], sw[0..n]);
            self.client.received(n);
            self.server.sent(n);
        }
    }

    fn handshake(self: *Wire) !void {
        var client_done = false;
        var server_done = false;
        for (0..10_000) |_| {
            self.move();
            if (!client_done) switch (try self.client.next()) {
                .handshake_complete => client_done = true,
                .need_input, .need_output, .progress => {},
                else => return error.UnexpectedClientEvent,
            };
            if (!server_done) switch (try self.server.next()) {
                .handshake_complete => server_done = true,
                .need_input, .need_output, .progress => {},
                else => return error.UnexpectedServerEvent,
            };
            if (client_done and server_done) return;
        }
        return error.HandshakeStuck;
    }

    fn clientEvent(self: *Wire) !TransportClient.Event {
        for (0..10_000) |_| {
            self.move();
            switch (try self.client.next()) {
                .need_input, .need_output, .progress => continue,
                else => |event| return event,
            }
        }
        return error.ClientStuck;
    }

    fn serverEvent(self: *Wire) !Server.Event {
        for (0..10_000) |_| {
            self.move();
            switch (try self.server.next()) {
                .need_input, .need_output, .progress => continue,
                else => |event| return event,
            }
        }
        return error.ServerStuck;
    }
};

// RFC 8446 §4.4.2-§4.4.4 — the caller-driven client exposes the authenticated
// self-signed leaf fingerprint after it releases its handshake scratch.
test "client transport: self-signed fingerprint survives extraction" {
    var w: Wire = undefined;
    try w.initWithIdentity(.leaf_fingerprint);
    defer w.deinit();
    try w.handshake();
    try testing.expectEqual(
        expectedFingerprint(cert),
        w.client.peerCertificateFingerprint().?,
    );
    try testing.expectEqual(
        @as(?tls.certificate.Fingerprint, null),
        w.server.clientCertificateFingerprint(),
    );
}

// RFC 8446 §4.4.4, §3.1 — a caller-driven client completes the handshake with
// the caller-driven server and both report the ALPN protocol.
test "client transport: handshake completes and reports ALPN" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();
    try testing.expect(w.client.isConnected());
    try testing.expect(w.server.isConnected());
    try testing.expectEqualStrings("h2", w.client.selectedAlpn().?);
    try testing.expectEqualStrings("h2", w.server.selectedAlpn().?);
}

// RFC 8446 §5.1 — application records cross in both directions once connected.
test "client transport: one message each way" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();

    try testing.expectEqual(@as(usize, 4), try w.client.write("ping"));
    switch (try w.serverEvent()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings("ping", bytes);
            w.server.consumeApplication(bytes.len);
        },
        else => return error.UnexpectedServerEvent,
    }

    try testing.expectEqual(@as(usize, 4), try w.server.write("pong"));
    switch (try w.clientEvent()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings("pong", bytes);
            w.client.consumeApplication(bytes.len);
        },
        else => return error.UnexpectedClientEvent,
    }
}

// RFC 8446 §4.6.1, §5.1 — the client transport reassembles a fragmented
// post-handshake ticket from Buffers.reassembly and keeps application data
// flowing afterward.
test "client transport: fragmented NewSessionTicket reassembles" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();

    var raw_buf: [64]u8 = undefined;
    const raw = try tls.ClientHandshake.NewSessionTicket.encode(&raw_buf, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 0xaabbccdd,
        .ticket_nonce = &.{ 0x01, 0x02 },
        .ticket = &.{ 0x10, 0x11, 0x12 },
    });
    const split = 9;
    var wire_buf: [128]u8 = undefined;
    const first = try w.server.session.tx.encrypt(.handshake, raw[0..split], &wire_buf);
    {
        const dest = w.client.receiveBuffer();
        try testing.expect(dest.len >= first.len);
        @memcpy(dest[0..first.len], first);
        w.client.received(first.len);
    }
    var got_ticket = false;
    for (0..100) |_| switch (try w.client.next()) {
        .need_input, .need_output, .progress => {},
        .new_session_ticket => |nst| {
            try testing.expectEqual(@as(u32, 3600), nst.ticket_lifetime);
            try testing.expectEqualSlices(u8, &.{ 0x10, 0x11, 0x12 }, nst.ticket);
            got_ticket = true;
            break;
        },
        else => return error.UnexpectedClientEvent,
    };
    try testing.expect(!got_ticket);
    const second = try w.server.session.tx.encrypt(.handshake, raw[split..], &wire_buf);
    {
        const dest = w.client.receiveBuffer();
        try testing.expect(dest.len >= second.len);
        @memcpy(dest[0..second.len], second);
        w.client.received(second.len);
    }
    for (0..100) |_| switch (try w.client.next()) {
        .need_input, .need_output, .progress => {},
        .new_session_ticket => |nst| {
            try testing.expectEqual(@as(u32, 3600), nst.ticket_lifetime);
            try testing.expectEqualSlices(u8, &.{ 0x10, 0x11, 0x12 }, nst.ticket);
            got_ticket = true;
            break;
        },
        else => return error.UnexpectedClientEvent,
    };
    try testing.expect(got_ticket);

    const app = try w.server.session.sendApplicationData("ok", &wire_buf);
    {
        const dest = w.client.receiveBuffer();
        try testing.expect(dest.len >= app.len);
        @memcpy(dest[0..app.len], app);
        w.client.received(app.len);
        w.server.session.completeWrite();
    }
    for (0..100) |_| switch (try w.client.next()) {
        .need_input, .need_output, .progress => {},
        .application_data => |data| {
            try testing.expectEqualStrings("ok", data);
            w.client.consumeApplication(data.len);
            break;
        },
        else => return error.UnexpectedClientEvent,
    };
}

// RFC 8446 §5.5 — at the TX usage-limit threshold write() queues
// KeyUpdate(update_not_requested) under the old key and returns WouldBlock
// without accepting plaintext; after draining, the retry uses the new epoch.
test "client transport: automatic KeyUpdate before the AEAD usage limit" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();

    const limit = tls.aead.keyUsageLimit(.aes_128_gcm_sha256);
    w.client.session.tx.seq = limit - 1;
    // The server has already authenticated the same number of records from
    // this client, so its RX sequence tracks the client's TX sequence.
    w.server.session.rx.seq = limit - 1;

    try testing.expectError(error.WouldBlock, w.client.write("ping"));
    try testing.expect(w.client.sendBuffer().len != 0);
    w.move();
    switch (try w.server.next()) {
        .key_update => |request| try testing.expectEqual(
            tls.ClientHandshake.KeyUpdateRequest.update_not_requested,
            request,
        ),
        else => return error.UnexpectedServerEvent,
    }

    // The retried write is accepted under the ratcheted TX epoch.
    try testing.expectEqual(@as(usize, 4), try w.client.write("ping"));
    switch (try w.serverEvent()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings("ping", bytes);
            w.server.consumeApplication(bytes.len);
        },
        else => return error.UnexpectedServerEvent,
    }
}

// A partial write is normal: the caller acks bytes the socket accepted.
test "client transport: accepts a one-byte-at-a-time drain" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();

    try testing.expectEqual(@as(usize, 4), try w.client.write("ping"));
    while (w.client.sendBuffer().len != 0) {
        const before = w.client.sendBuffer().len;
        const dest = w.server.receiveBuffer();
        @memcpy(dest[0..1], w.client.sendBuffer()[0..1]);
        w.server.received(1);
        w.client.sent(1);
        try testing.expectEqual(before - 1, w.client.sendBuffer().len);
    }
    switch (try w.serverEvent()) {
        .application_data => |bytes| try testing.expectEqualStrings("ping", bytes),
        else => return error.UnexpectedServerEvent,
    }
}

// RFC 8446 §6.1 — close_notify ends RX only; the peer can still send, and the
// two events stay distinguishable at the client transport.
test "client transport: close_notify is not closed" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();

    try w.server.closeWrite();
    try testing.expectEqual(TransportClient.Event.close_notify, try w.clientEvent());
    try testing.expectEqual(TransportClient.Event.closed, try w.clientEvent());
    // The client's TX is still open after its RX ended.
    try testing.expectEqual(@as(usize, 4), try w.client.write("ping"));
    switch (try w.serverEvent()) {
        .application_data => |bytes| try testing.expectEqualStrings("ping", bytes),
        else => return error.UnexpectedServerEvent,
    }
}

// RFC 8446 §6.1 — the same distinction in the other direction: the client's
// close_notify ends the server's RX, and the server can still answer.
test "server transport: close_notify is not closed" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();

    try w.client.closeWrite();
    try testing.expectEqual(Server.Event.close_notify, try w.serverEvent());
    try testing.expectEqual(Server.Event.closed, try w.serverEvent());
    try testing.expectEqual(@as(usize, 4), try w.server.write("pong"));
}

// std's Bundle.parseCert walks a certificate with unchecked reads, so a short
// or truncated DER panics in debug and reads out of bounds in fast mode.
// Caller-supplied PEM reaches it, so the outer TLV is rejected first. Each case
// below panicked through the loader before the guard existed.
test "anchors: structurally invalid DER is an error, not a crash" {
    const short_sequence = [_]u8{ 0x30, 0x03, 0x02, 0x01, 0x01 };
    const one_byte = [_]u8{0x30};
    const no_body: [0]u8 = .{};
    const length_past_end = [_]u8{ 0x30, 0x84, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00 };
    const not_a_sequence = [_]u8{ 0x02, 0x01, 0x00 };
    const cases = [_][]const u8{
        &short_sequence,
        &one_byte,
        &no_body,
        &length_past_end,
        &not_a_sequence,
    };
    for (cases) |der| {
        var pem_buf: [128]u8 = undefined;
        const pem = try encodePem(&pem_buf, der);
        var bundle: Certificate.Bundle = .empty;
        defer bundle.deinit(testing.allocator);
        try testing.expectError(error.InvalidCertificateDer, anchors.addCertsFromPemBytes(
            &bundle,
            testing.allocator,
            pem,
            anchor_time,
        ));
        try testing.expectEqual(@as(usize, 0), bundle.bytes.items.len);
    }
}

test "anchors: trailing bytes after the certificate are rejected" {
    var pem_buf: [32768]u8 = undefined;
    var der_buf: [8192]u8 = undefined;
    const der_len = fixtures.key_capacity_root_der.len;
    @memcpy(der_buf[0..der_len], &fixtures.key_capacity_root_der);
    der_buf[der_len] = 0x00;
    const pem = try encodePem(&pem_buf, der_buf[0 .. der_len + 1]);

    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try testing.expectError(error.InvalidCertificateDer, anchors.addCertsFromPemBytes(
        &bundle,
        testing.allocator,
        pem,
        anchor_time,
    ));
}

// The guard is the only thing between caller bytes and std's unchecked parser,
// so pin it with random input rather than three crafted cases. Before the guard
// this panicked on the first short block; with it removed, it panics here.
test "anchors: random DER never panics" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var der_buf: [96]u8 = undefined;
    var pem_buf: [256]u8 = undefined;

    for (0..4_000) |_| {
        const len = random.uintLessThan(usize, der_buf.len + 1);
        random.bytes(der_buf[0..len]);
        // Bias toward the shape that reaches std's parser: a SEQUENCE prefix.
        if (len >= 2 and random.boolean()) {
            der_buf[0] = 0x30;
            der_buf[1] = @intCast(len - 2);
        }
        const pem = try encodePem(&pem_buf, der_buf[0..len]);

        var bundle: Certificate.Bundle = .empty;
        defer bundle.deinit(testing.allocator);
        _ = anchors.addCertsFromPemBytes(
            &bundle,
            testing.allocator,
            pem,
            anchor_time,
        ) catch |err| {
            try testing.expect(err == error.InvalidCertificateDer);
            try testing.expectEqual(@as(usize, 0), bundle.bytes.items.len);
            continue;
        };
        // A structurally valid certificate would have to parse, not panic.
        try testing.expectEqual(@as(usize, 0), bundle.bytes.items.len);
    }
}

fn tempDirPath(tmp: *testing.TmpDir, name: []const u8, buf: []u8) ![]const u8 {
    return std.mem.print(buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], name });
}

// Audit M6 — ML-DSA roots are unknown to std's Bundle.parseCert; tls must
// install them itself so an ML-DSA chain can anchor.
test "anchors: ML-DSA root loads and anchors a chain" {
    var pem_buf: [32768]u8 = undefined;
    const pem = try encodePem(&pem_buf, &fixtures.mldsa65_root_der);
    var bundle = try anchoredBundle(pem, 1_800_000_000);
    defer bundle.deinit(testing.allocator);

    var msg_buf: [16384]u8 = undefined;
    const msg = try tls.certificate.encode(&msg_buf, &.{}, &.{
        &fixtures.mldsa65_leaf_ec_der,
    });
    var policy: tls.certificate.Policy = .init;
    policy.bundle = &bundle;
    policy.host_name = "localhost";
    policy.now_sec = 1_800_000_000;
    const public_key = try tls.certificate.parse(msg, policy);
    try testing.expect(public_key.len > 0);
}

// Audit M6 — PSS-signed and PSS-SPKI roots are dropped by std's parser too;
// tls's parser must recognize both.
test "anchors: RSASSA-PSS roots load" {
    const roots = [_][]const u8{
        &fixtures.rsa_pss_signed_cert_der,
        &fixtures.rsa_pss_spki_cert_der,
    };
    for (roots) |root_der| {
        var pem_buf: [32768]u8 = undefined;
        const pem = try encodePem(&pem_buf, root_der);
        var bundle: Certificate.Bundle = .empty;
        defer bundle.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 1), try anchors.addCertsFromPemBytes(
            &bundle,
            testing.allocator,
            pem,
            1_800_000_000,
        ));
        try testing.expectEqual(@as(usize, 1), bundle.map.count());
    }
}

// Audit M6 — a CA root signed with RSASSA-PSS (rsaEncryption SPKI) must anchor
// a leaf it signed with PSS; std's parser drops the root as an unknown
// AlgorithmIdentifier.
test "anchors: RSASSA-PSS-signed CA root anchors a chain" {
    var pem_buf: [32768]u8 = undefined;
    const pem = try encodePem(&pem_buf, &fixtures.pss_ca_root_der);
    var bundle = try anchoredBundle(pem, 1_800_000_000);
    defer bundle.deinit(testing.allocator);

    var msg_buf: [16384]u8 = undefined;
    const msg = try tls.certificate.encode(&msg_buf, &.{}, &.{
        &fixtures.pss_ca_leaf_der,
    });
    var policy: tls.certificate.Policy = .init;
    policy.bundle = &bundle;
    policy.host_name = "pss-root.test";
    policy.now_sec = 1_800_000_000;
    const public_key = try tls.certificate.parse(msg, policy);
    try testing.expect(public_key.len > 0);
}

// Audit M5 — two roots sharing one subject must both remain usable. The 87
// and 65 ML-DSA roots carry the same subject with different keys.
test "anchors: two same-subject roots both anchor their chains" {
    var pem87_buf: [32768]u8 = undefined;
    var pem65_buf: [32768]u8 = undefined;
    var combined: [65536]u8 = undefined;
    const pem87 = try encodePem(&pem87_buf, &fixtures.mldsa87_root_der);
    const pem65 = try encodePem(&pem65_buf, &fixtures.mldsa65_root_der);
    @memcpy(combined[0..pem87.len], pem87);
    @memcpy(combined[pem87.len..][0..pem65.len], pem65);
    const pem = combined[0 .. pem87.len + pem65.len];

    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    const counts = try anchors.addCertsFromPemBytesCounted(
        &bundle,
        testing.allocator,
        pem,
        1_800_000_000,
    );
    try testing.expectEqual(@as(u32, 2), counts.added);
    try testing.expectEqual(
        fixtures.mldsa87_root_der.len + fixtures.mldsa65_root_der.len,
        bundle.bytes.items.len,
    );
    // Both certificates are in bytes; the single-valued std map still has one
    // subject entry, and tls's policy scanner tries both candidates.
    try testing.expectEqual(@as(usize, 1), bundle.map.count());

    var msg_buf: [16384]u8 = undefined;
    const msg = try tls.certificate.encode(&msg_buf, &.{}, &.{
        &fixtures.mldsa65_leaf_ec_der,
    });
    var policy: tls.certificate.Policy = .init;
    policy.bundle = &bundle;
    policy.host_name = "localhost";
    policy.now_sec = 1_800_000_000;
    const public_key = try tls.certificate.parse(msg, policy);
    try testing.expect(public_key.len > 0);
}

// Audit L1 — one well-formed but unsupported certificate must be skipped and
// counted instead of failing the whole store; malformed DER stays an error.
test "anchors: well-formed unsupported certificates are skipped and counted" {
    var good_buf: [32768]u8 = undefined;
    var bad_buf: [32768]u8 = undefined;
    var combined: [65536]u8 = undefined;
    const good = try encodePem(&good_buf, &fixtures.key_capacity_root_der);
    const unsupported = try encodePem(&bad_buf, &fixtures.extension_critical_der);
    @memcpy(combined[0..good.len], good);
    @memcpy(combined[good.len..][0..unsupported.len], unsupported);
    const pem = combined[0 .. good.len + unsupported.len];

    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    const counts = try anchors.addCertsFromPemBytesCounted(
        &bundle,
        testing.allocator,
        pem,
        anchor_time,
    );
    try testing.expectEqual(@as(u32, 1), counts.added);
    try testing.expectEqual(@as(u32, 1), counts.unsupported);
    try testing.expectEqual(fixtures.key_capacity_root_der.len, bundle.bytes.items.len);
    try testing.expectEqual(@as(usize, 1), bundle.map.count());
}

// Audit M3/L1 — SystemOptions overrides work without environment reads, and
// the file loader skips an unsupported root while loading the good one.
test "anchors: loadSystem cert_file override skips unsupported roots" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var good_buf: [32768]u8 = undefined;
    var bad_buf: [32768]u8 = undefined;
    var combined: [65536]u8 = undefined;
    const good = try encodePem(&good_buf, &fixtures.key_capacity_root_der);
    const unsupported = try encodePem(&bad_buf, &fixtures.extension_critical_der);
    @memcpy(combined[0..good.len], good);
    @memcpy(combined[good.len..][0..unsupported.len], unsupported);
    const pem = combined[0 .. good.len + unsupported.len];
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ca.pem", .data = pem });

    var path_buf: [256]u8 = undefined;
    const path = try tempDirPath(&tmp, "ca.pem", &path_buf);

    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    const counts = try anchors.addSystemCerts(
        &bundle,
        testing.allocator,
        anchor_time,
        .{ .cert_file = path },
    );
    try testing.expectEqual(@as(u32, 1), counts.added);
    try testing.expectEqual(@as(u32, 1), counts.unsupported);
    try testing.expectEqual(@as(usize, 1), bundle.map.count());

    var loaded = try anchors.loadSystem(
        testing.allocator,
        anchor_time,
        .{ .cert_file = path },
    );
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), loaded.map.count());
}

// Audit W5/L5 — a FIFO or symlink to a FIFO in a trust directory must not
// block the loader; regular files and symlinks to regular files still load.
test "anchors: FIFO and symlink-to-FIFO are skipped without blocking" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var pem_buf: [32768]u8 = undefined;
    const pem = try encodePem(&pem_buf, &fixtures.key_capacity_root_der);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ca.pem", .data = pem });
    try tmp.dir.symLink(testing.io, "ca.pem", "good-link.pem", .{});

    var fifo_path_buf: [256]u8 = undefined;
    const fifo_path = try tempDirPath(&tmp, "fifo.pem", &fifo_path_buf);
    const fifo_z = try posix.toPosixPath(fifo_path);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&fifo_z, 0o600));
    try tmp.dir.symLink(testing.io, "fifo.pem", "fifo-link.pem", .{});

    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try testing.expectError(
        error.IoFailed,
        anchors.addCertsFromFile(&bundle, testing.allocator, fifo_path, anchor_time),
    );
    try testing.expectEqual(@as(usize, 0), bundle.bytes.items.len);

    var dir_buf: [256]u8 = undefined;
    const dir_path = try std.mem.print(
        &dir_buf,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path[0..]},
    );
    const counts = try anchors.addSystemCerts(
        &bundle,
        testing.allocator,
        anchor_time,
        .{ .cert_dir = dir_path },
    );
    try testing.expectEqual(@as(u32, 2), counts.added);
    try testing.expectEqual(@as(usize, 1), bundle.map.count());
}

// A blocking reader has a finite destination, so it takes a prefix and comes
// back: a partial consume must keep the tail deliverable, with no copy on the
// caller's side.
test "server transport: partial consume keeps the tail" {
    var w: Wire = undefined;
    try w.init();
    defer w.deinit();
    try w.handshake();

    try testing.expectEqual(@as(usize, 8), try w.client.write("abcdefgh"));
    switch (try w.serverEvent()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings("abcdefgh", bytes);
            w.server.consumeApplication(3);
        },
        else => return error.UnexpectedServerEvent,
    }
    switch (try w.server.next()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings("defgh", bytes);
            w.server.consumeApplication(bytes.len);
        },
        else => return error.UnexpectedServerEvent,
    }
}

const ResumptionLookup = struct {
    ring: *const tls.ticket.KeyRing,
    policy: tls.ticket.OpenPolicy,
    calls: usize = 0,
    hits: usize = 0,

    fn pskLookup(self: *ResumptionLookup) tls.ServerHandshake.PskLookup {
        return .{ .context = self, .lookup = lookup };
    }

    fn lookup(
        context: *anyopaque,
        query: *const tls.ServerHandshake.PskQuery,
        out: *tls.ServerHandshake.PskEntry,
    ) bool {
        const self: *ResumptionLookup = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (!self.ring.openEntry(query, self.policy, out)) return false;
        self.hits += 1;
        return true;
    }
};

const ResumptionWire = struct {
    client: TransportClient,
    server: Server,
    key: PrivateKey,
    record: [tls.RecordBuffer.min_storage]u8,
    out: [frame.max_wire_record_len]u8,
    scratch: Server.HandshakeScratch,
    client_record: [tls.RecordBuffer.min_storage]u8,
    client_out: [frame.max_wire_record_len]u8,
    client_reassembly: [64]u8 = undefined,
    client_scratch: TransportClient.HandshakeScratch,
    client_peer_cert: [2048]u8,
    server_wire_bytes: usize = 0,

    const Config = struct {
        resumption: ?TransportClient.Options.Resumption = null,
        psk_lookup: ?tls.ServerHandshake.PskLookup = null,
        issue_tickets: u8 = 0,
        record_size_limit: ?u16 = null,
        host_name: []const u8 = "ztls.server.test",
        now_sec: i64 = 1_790_000_000,
        cert_der: []const u8 = cert,
        key_scalar: *const [32]u8 = scalar,
        client_scratch: ?*TransportClient.HandshakeScratch = null,
        key_log: ?tls.traffic_secrets.KeyLog = null,
    };

    fn init(self: *ResumptionWire, cfg: Config) !void {
        self.server_wire_bytes = 0;
        self.client_peer_cert = @splat(0);
        self.key = try .fromP256Scalar(cfg.key_scalar);
        errdefer self.key.deinit();
        const client_scratch = cfg.client_scratch orelse &self.client_scratch;
        try self.client.init(&.{
            .insecure_no_chain_anchor = true,
            .host_name = cfg.host_name,
            .now_sec = cfg.now_sec,
            .alpn = &.{"h2"},
            .resumption = cfg.resumption,
            .key_log = cfg.key_log,
        }, client_scratch, .{
            .keypairs = try .init(try .generate()),
            .host_name = cfg.host_name,
            .now_sec = cfg.now_sec,
            .random = .init(@splat(0x31)),
            .alpn_protocols = &.{"h2"},
            .record_size_limit = cfg.record_size_limit,
            .peer_cert_buffer = &self.client_peer_cert,
        }, .{
            .record = &self.client_record,
            .out = &self.client_out,
            .reassembly = &self.client_reassembly,
        });
        errdefer self.client.deinit();
        try self.server.init(&.{
            .handshake = .{
                .supported_suites = &.{.aes_128_gcm_sha256},
                .alpn_protocols = &.{"h2"},
                .credentials = .{ .single = try .init(
                    .singleCert(cfg.cert_der),
                    self.key.signer(),
                ) },
                .psk_lookup = cfg.psk_lookup,
                .record_size_limit = cfg.record_size_limit,
            },
            .issue_tickets = cfg.issue_tickets,
        }, &self.scratch, .{
            .keypairs = try .init(try .generate()),
            .random = .init(@splat(0x72)),
        }, .{ .record = &self.record, .out = &self.out });
    }

    fn deinit(self: *ResumptionWire) void {
        self.server.deinit();
        self.client.deinit();
        self.key.deinit();
        self.* = undefined;
    }

    fn move(self: *ResumptionWire) void {
        const cw = self.client.sendBuffer();
        if (cw.len != 0) {
            const dest = self.server.receiveBuffer();
            const n = @min(cw.len, dest.len);
            @memcpy(dest[0..n], cw[0..n]);
            self.server.received(n);
            self.client.sent(n);
        }
        const sw = self.server.sendBuffer();
        if (sw.len != 0) {
            const dest = self.client.receiveBuffer();
            const n = @min(sw.len, dest.len);
            @memcpy(dest[0..n], sw[0..n]);
            self.client.received(n);
            self.server.sent(n);
            self.server_wire_bytes += n;
        }
    }

    fn feedServer(self: *ResumptionWire, record: []const u8) !void {
        const dest = self.server.receiveBuffer();
        try testing.expect(dest.len >= record.len);
        @memcpy(dest[0..record.len], record);
        self.server.received(record.len);
    }

    fn handshakeAndCollectTicket(
        self: *ResumptionWire,
        ring: ?*const tls.ticket.KeyRing,
        issued_at_ms: i64,
        lifetime_sec: u32,
        age_add: u32,
        expect_ticket: bool,
    ) !?tls.ClientHandshake.SessionTicket {
        var client_done = false;
        var server_done = false;
        var derived: ?tls.ClientHandshake.SessionTicket = null;
        for (0..10_000) |_| {
            self.move();
            switch (try self.client.next()) {
                .handshake_complete => client_done = true,
                .new_session_ticket => |nst| {
                    derived = try self.client.deriveSessionTicket(nst);
                },
                .need_input, .need_output, .progress => {},
                else => return error.UnexpectedClientEvent,
            }
            if (!server_done) switch (try self.server.next()) {
                .handshake_complete => server_done = true,
                .issue_ticket => |info| {
                    if (ring) |r| {
                        var id_buf: [tls.ticket.max_sealed_len]u8 = undefined;
                        const sealed = try r.seal(.{
                            .psk = info.psk,
                            .nonce = @splat(0x42),
                            .ticket_age_add = age_add,
                            .issued_at_ms = issued_at_ms,
                            .lifetime_sec = lifetime_sec,
                            .server_name = info.server_name,
                            .alpn = info.alpn,
                        }, &id_buf);
                        const res = try self.server.sendSessionTicket(.{
                            .ticket_lifetime = sealed.lifetime_sec,
                            .ticket_age_add = age_add,
                            .ticket = sealed.identity,
                        });
                        try testing.expectEqual(Server.TicketResult.queued, res);
                    } else {
                        self.server.skipSessionTicket();
                    }
                },
                .need_input, .need_output, .progress => {},
                else => return error.UnexpectedServerEvent,
            };
            if (client_done and server_done and (!expect_ticket or derived != null)) {
                return derived;
            }
        }
        return error.HandshakeStuck;
    }

    fn exchangePingPong(self: *ResumptionWire) !void {
        try testing.expectEqual(@as(usize, 4), try self.client.write("ping"));
        var got_ping = false;
        for (0..10_000) |_| {
            self.move();
            switch (try self.server.next()) {
                .application_data => |bytes| {
                    try testing.expectEqualStrings("ping", bytes);
                    self.server.consumeApplication(bytes.len);
                    got_ping = true;
                    break;
                },
                .need_input, .need_output, .progress => {},
                else => return error.UnexpectedServerEvent,
            }
        }
        try testing.expect(got_ping);
        try testing.expectEqual(@as(usize, 4), try self.server.write("pong"));
        var got_pong = false;
        for (0..10_000) |_| {
            self.move();
            switch (try self.client.next()) {
                .application_data => |bytes| {
                    try testing.expectEqualStrings("pong", bytes);
                    self.client.consumeApplication(bytes.len);
                    got_pong = true;
                    break;
                },
                .need_input, .need_output, .progress => {},
                else => return error.UnexpectedClientEvent,
            }
        }
        try testing.expect(got_pong);
    }
};

// RFC 8446 §4.2.11, §4.6.1 — full handshake issues a stateless ticket; second
// connection resumes with no server certificate, single lookup, and app data.
test "resumption: full handshake issues ticket and second connection resumes" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 1, 2, 3, 4 }, .secret = @splat(0xaa) });
    defer ring.secureZero();

    var w1: ResumptionWire = undefined;
    try w1.init(.{ .issue_tickets = 1 });
    defer w1.deinit();
    var ticket = (try w1.handshakeAndCollectTicket(&ring, 1_000_000, 3600, 0x11223344, true)).?;
    defer ticket.secureZero();
    try testing.expect(!w1.client.isResumed());
    try testing.expect(!w1.server.isResumed());
    // The full handshake retained the server Certificate message (type 0x0b).
    try testing.expectEqual(@as(u8, 0x0b), w1.client_peer_cert[0]);
    const full_server_bytes = w1.server_wire_bytes;

    var lookup: ResumptionLookup = .{
        .ring = &ring,
        .policy = .{ .now_ms = 1_005_000, .age_window_ms = 2_000 },
    };
    var w2: ResumptionWire = undefined;
    try w2.init(.{
        .resumption = .{ .ticket = &ticket, .age_ms = 5_000 },
        .psk_lookup = lookup.pskLookup(),
    });
    defer w2.deinit();
    _ = try w2.handshakeAndCollectTicket(null, 1_005_000, 3600, 0, false);
    try testing.expect(w2.client.isResumed());
    try testing.expect(w2.server.isResumed());
    try testing.expectEqual(@as(usize, 1), lookup.calls);
    try testing.expectEqual(@as(usize, 1), lookup.hits);
    // A resumed handshake sends no Certificate message to retain.
    try testing.expectEqual(@as(u8, 0), w2.client_peer_cert[0]);
    // Resumed server flight omits Certificate + CertificateVerify.
    try testing.expect(w2.server_wire_bytes < full_server_bytes);
    try testing.expectEqualStrings("h2", w2.client.selectedAlpn().?);
    try testing.expectEqualStrings("h2", w2.server.selectedAlpn().?);
    try w2.exchangePingPong();
}

// RFC 8446 §4.2.11 — a ticket sealed under an unknown key falls back cleanly
// to a full certificate handshake with no error and no extra round trip.
test "resumption: unknown server key falls back cleanly to full handshake" {
    var ring1: tls.ticket.KeyRing = .init(.{ .id = .{ 1, 0, 0, 1 }, .secret = @splat(0x11) });
    defer ring1.secureZero();
    var ring2: tls.ticket.KeyRing = .init(.{ .id = .{ 2, 0, 0, 2 }, .secret = @splat(0x22) });
    defer ring2.secureZero();

    var w1: ResumptionWire = undefined;
    try w1.init(.{ .issue_tickets = 1 });
    defer w1.deinit();
    var ticket = (try w1.handshakeAndCollectTicket(&ring1, 1_000_000, 3600, 99, true)).?;
    defer ticket.secureZero();

    var lookup: ResumptionLookup = .{
        .ring = &ring2,
        .policy = .{ .now_ms = 1_001_000 },
    };
    var w2: ResumptionWire = undefined;
    try w2.init(.{
        .resumption = .{ .ticket = &ticket, .age_ms = 1_000 },
        .psk_lookup = lookup.pskLookup(),
    });
    defer w2.deinit();
    _ = try w2.handshakeAndCollectTicket(null, 1_001_000, 3600, 0, false);
    try testing.expect(!w2.client.isResumed());
    try testing.expect(!w2.server.isResumed());
    try testing.expectEqual(@as(usize, 1), lookup.calls);
    try testing.expectEqual(@as(usize, 0), lookup.hits);
    try w2.exchangePingPong();
}

// RFC 8446 §4.2.11, §4.6.1 — a ticket older than the server's accepted age or
// outside the age window falls back cleanly; an expired client ticket skips
// offering PSK entirely.
test "resumption: expired ticket and stale age fall back cleanly" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 3, 3, 3, 3 }, .secret = @splat(0x33) });
    defer ring.secureZero();

    var w1: ResumptionWire = undefined;
    try w1.init(.{ .issue_tickets = 1 });
    defer w1.deinit();
    var ticket = (try w1.handshakeAndCollectTicket(&ring, 1_000_000, 600, 0xabcdef01, true)).?;
    defer ticket.secureZero();

    // Server max_age_ms rejects a ticket that is still valid on the client.
    var expired_lookup: ResumptionLookup = .{
        .ring = &ring,
        .policy = .{ .now_ms = 1_120_000, .max_age_ms = 60_000 },
    };
    var w2: ResumptionWire = undefined;
    try w2.init(.{
        .resumption = .{ .ticket = &ticket, .age_ms = 120_000 },
        .psk_lookup = expired_lookup.pskLookup(),
    });
    defer w2.deinit();
    _ = try w2.handshakeAndCollectTicket(null, 1_120_000, 600, 0, false);
    try testing.expect(!w2.client.isResumed());
    try testing.expect(!w2.server.isResumed());
    try testing.expectEqual(@as(usize, 0), expired_lookup.hits);
    try w2.exchangePingPong();

    // Server age_window_ms rejects a mismatched client-reported age.
    var stale_age_lookup: ResumptionLookup = .{
        .ring = &ring,
        .policy = .{ .now_ms = 1_030_000, .age_window_ms = 5_000 },
    };
    var w3: ResumptionWire = undefined;
    try w3.init(.{
        .resumption = .{ .ticket = &ticket, .age_ms = 1_000 },
        .psk_lookup = stale_age_lookup.pskLookup(),
    });
    defer w3.deinit();
    _ = try w3.handshakeAndCollectTicket(null, 1_030_000, 600, 0, false);
    try testing.expect(!w3.client.isResumed());
    try testing.expect(!w3.server.isResumed());
    try testing.expectEqual(@as(usize, 0), stale_age_lookup.hits);

    // Client-expired ticket skips offering PSK without contacting lookup.
    var client_expired_lookup: ResumptionLookup = .{
        .ring = &ring,
        .policy = .{ .now_ms = 1_001_000 },
    };
    var w4: ResumptionWire = undefined;
    try w4.init(.{
        .resumption = .{ .ticket = &ticket, .age_ms = 600_000 },
        .psk_lookup = client_expired_lookup.pskLookup(),
    });
    defer w4.deinit();
    _ = try w4.handshakeAndCollectTicket(null, 1_001_000, 600, 0, false);
    try testing.expect(!w4.client.isResumed());
    try testing.expectEqual(@as(usize, 0), client_expired_lookup.calls);
}

// RFC 8446 §4.6.1 — rotating the server key ring keeps prior-key tickets
// resumable until evicted, then falls back cleanly.
test "resumption: key rotation between connections" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 0, 0, 0, 1 }, .secret = @splat(0x11) });
    defer ring.secureZero();

    var w1: ResumptionWire = undefined;
    try w1.init(.{ .issue_tickets = 1 });
    defer w1.deinit();
    var ticket = (try w1.handshakeAndCollectTicket(&ring, 1_000_000, 3600, 77, true)).?;
    defer ticket.secureZero();

    // Rotate once: old key still accepted.
    ring.rotate(.{ .id = .{ 0, 0, 0, 2 }, .secret = @splat(0x22) });
    var lookup1: ResumptionLookup = .{ .ring = &ring, .policy = .{ .now_ms = 1_002_000 } };
    var w2: ResumptionWire = undefined;
    try w2.init(.{
        .resumption = .{ .ticket = &ticket, .age_ms = 2_000 },
        .psk_lookup = lookup1.pskLookup(),
    });
    defer w2.deinit();
    _ = try w2.handshakeAndCollectTicket(null, 1_002_000, 3600, 0, false);
    try testing.expect(w2.client.isResumed());
    try testing.expect(w2.server.isResumed());
    try testing.expectEqual(@as(usize, 1), lookup1.hits);

    // Rotate past ring capacity: original key evicted -> full handshake fallback.
    ring.rotate(.{ .id = .{ 0, 0, 0, 3 }, .secret = @splat(0x33) });
    ring.rotate(.{ .id = .{ 0, 0, 0, 4 }, .secret = @splat(0x44) });
    ring.rotate(.{ .id = .{ 0, 0, 0, 5 }, .secret = @splat(0x55) });
    var lookup2: ResumptionLookup = .{ .ring = &ring, .policy = .{ .now_ms = 1_003_000 } };
    var w3: ResumptionWire = undefined;
    try w3.init(.{
        .resumption = .{ .ticket = &ticket, .age_ms = 3_000 },
        .psk_lookup = lookup2.pskLookup(),
    });
    defer w3.deinit();
    _ = try w3.handshakeAndCollectTicket(null, 1_003_000, 3600, 0, false);
    try testing.expect(!w3.client.isResumed());
    try testing.expect(!w3.server.isResumed());
    try testing.expectEqual(@as(usize, 0), lookup2.hits);
}

// Unanswered Event.issue_ticket must implicitly discard and wipe the prepared
// TicketPsk on the next next() call rather than wedging or failing extraction.
test "resumption: unanswered issue_ticket discards cleanly on next()" {
    var w: ResumptionWire = undefined;
    try w.init(.{ .issue_tickets = 1 });
    defer w.deinit();

    var saw_issue = false;
    var client_done = false;
    var server_done = false;
    for (0..10_000) |_| {
        w.move();
        if (!client_done) switch (try w.client.next()) {
            .handshake_complete => client_done = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedClientEvent,
        };
        if (!server_done) switch (try w.server.next()) {
            // Deliberately neither sendSessionTicket nor skipSessionTicket.
            .issue_ticket => saw_issue = true,
            .handshake_complete => server_done = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedServerEvent,
        };
        if (client_done and server_done) break;
    }
    try testing.expect(saw_issue);
    try testing.expect(client_done and server_done);
    try w.exchangePingPong();
}

// RFC 8446 §4.6.1 — client application data pipelined behind Finished stays in
// RecordBuffer until ticket issuance drains and handshake_complete fires.
test "resumption: pipelined client app data does not overtake issue_ticket" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 5, 6, 7, 8 }, .secret = @splat(0x55) });
    defer ring.secureZero();
    var w: ResumptionWire = undefined;
    try w.init(.{ .issue_tickets = 1 });
    defer w.deinit();

    var client_done = false;
    var pipelined_sent = false;
    var saw_issue = false;
    var server_done = false;
    var got_app = false;
    var got_ticket = false;

    for (0..10_000) |_| {
        w.move();
        switch (try w.client.next()) {
            .handshake_complete => {
                client_done = true;
                // Pipeline application data immediately after Finished.
                try testing.expectEqual(@as(usize, 5), try w.client.write("early"));
                pipelined_sent = true;
            },
            .new_session_ticket => got_ticket = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedClientEvent,
        }
        // Push client bytes (Finished + pipelined app record) into server RX.
        w.move();
        switch (try w.server.next()) {
            .issue_ticket => |info| {
                try testing.expect(!server_done);
                try testing.expect(!got_app);
                saw_issue = true;
                var id_buf: [tls.ticket.max_sealed_len]u8 = undefined;
                const sealed = try ring.seal(.{
                    .psk = info.psk,
                    .nonce = @splat(0x99),
                    .ticket_age_add = 5,
                    .issued_at_ms = 1_000_000,
                    .lifetime_sec = 600,
                    .server_name = info.server_name,
                    .alpn = info.alpn,
                }, &id_buf);
                _ = try w.server.sendSessionTicket(.{
                    .ticket_lifetime = sealed.lifetime_sec,
                    .ticket_age_add = 5,
                    .ticket = sealed.identity,
                });
            },
            .handshake_complete => {
                try testing.expect(saw_issue);
                try testing.expect(!got_app);
                server_done = true;
            },
            .application_data => |bytes| {
                try testing.expect(server_done);
                try testing.expectEqualStrings("early", bytes);
                w.server.consumeApplication(bytes.len);
                got_app = true;
            },
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedServerEvent,
        }
        if (client_done and pipelined_sent and server_done and got_app and got_ticket) break;
    }
    try testing.expect(saw_issue and server_done and got_app and got_ticket);
}

// RFC 8449 §4 — when a peer negotiates record_size_limit=64, an unfragmented
// stateless ticket (~92B) cannot fit in one record; sendSessionTicket skips
// cleanly without failing the authenticated session or leaving pending state.
test "resumption: record_size_limit=64 skips oversized ticket cleanly" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 9, 9, 9, 9 }, .secret = @splat(0x77) });
    defer ring.secureZero();
    var w: ResumptionWire = undefined;
    try w.init(.{ .issue_tickets = 1, .record_size_limit = 64 });
    defer w.deinit();

    var saw_skipped = false;
    var client_done = false;
    var server_done = false;
    for (0..20_000) |_| {
        w.move();
        if (!client_done) switch (try w.client.next()) {
            .handshake_complete => client_done = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedClientEvent,
        };
        if (!server_done) switch (try w.server.next()) {
            .issue_ticket => |info| {
                var id_buf: [tls.ticket.max_sealed_len]u8 = undefined;
                const sealed = try ring.seal(.{
                    .psk = info.psk,
                    .nonce = @splat(0xaa),
                    .ticket_age_add = 1,
                    .issued_at_ms = 1_000_000,
                    .lifetime_sec = 600,
                    .server_name = info.server_name,
                    .alpn = info.alpn,
                }, &id_buf);
                const result = try w.server.sendSessionTicket(.{
                    .ticket_lifetime = sealed.lifetime_sec,
                    .ticket_age_add = 1,
                    .ticket = sealed.identity,
                });
                try testing.expectEqual(Server.TicketResult.skipped_record_limit, result);
                saw_skipped = true;
            },
            .handshake_complete => server_done = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedServerEvent,
        };
        if (client_done and server_done) break;
    }
    try testing.expect(saw_skipped);
    try testing.expect(client_done and server_done);
    try w.exchangePingPong();
}

fn startFragmentedClientHello(w: *ResumptionWire) !void {
    switch (try w.client.next()) {
        .need_output => {},
        else => return error.UnexpectedClientEvent,
    }
    const hello_wire = w.client.sendBuffer();
    const hello_hdr = try frame.parseHeader(hello_wire);
    try testing.expectEqual(frame.ContentType.handshake, hello_hdr.content_type);
    try testing.expectEqual(frame.header_len + hello_hdr.length(), hello_wire.len);
    const hello_msg = hello_wire[frame.header_len..][0..hello_hdr.length()];
    const split_at = hello_msg.len / 2;
    const remaining = hello_msg.len - split_at;

    var first_buf: [8192]u8 = undefined;
    var second_buf: [8192]u8 = undefined;
    try testing.expect(split_at <= first_buf.len - frame.header_len);
    try testing.expect(remaining <= second_buf.len - frame.header_len);
    const first_header: frame.Header = .init(.handshake, @intCast(split_at));
    first_header.write(first_buf[0..frame.header_len]);
    @memcpy(first_buf[frame.header_len..][0..split_at], hello_msg[0..split_at]);
    const second_header: frame.Header = .init(.handshake, @intCast(remaining));
    second_header.write(second_buf[0..frame.header_len]);
    @memcpy(second_buf[frame.header_len..][0..remaining], hello_msg[split_at..]);
    w.client.sent(hello_wire.len);

    try w.feedServer(first_buf[0 .. frame.header_len + split_at]);
    try testing.expectEqual(Server.Event.progress, try w.server.next());
    try testing.expectEqual(split_at, w.scratch.hs.ch_buf.len);

    try w.feedServer(second_buf[0 .. frame.header_len + remaining]);
    try testing.expectEqual(Server.Event.need_output, try w.server.next());
    try testing.expectEqual(@as(usize, 0), w.scratch.hs.ch_buf.len);
    const response = w.server.sendBuffer();
    try testing.expect(response.len > 0);
    try testing.expect(response.len <= tls.ServerHandshake.max_server_hello_out_len);
    const response_storage = w.scratch.storage[tls.ServerHandshake.ch_reassembly_buffer_size..];
    try testing.expectEqual(@intFromPtr(response_storage.ptr), @intFromPtr(response.ptr));
    w.move();
    try testing.expectEqual(@as(usize, 0), w.server.sendBuffer().len);
}

fn finishSharedScratchHandshake(
    w: *ResumptionWire,
    ring: *const tls.ticket.KeyRing,
    expected: Server.TicketResult,
) !void {
    var client_done = false;
    var server_done = false;
    var saw_issue = false;
    var got_ticket = false;
    for (0..20_000) |_| {
        w.move();
        switch (try w.client.next()) {
            .handshake_complete => client_done = true,
            .new_session_ticket => |nst| {
                var ticket = try w.client.deriveSessionTicket(nst);
                ticket.secureZero();
                got_ticket = true;
            },
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedClientEvent,
        }
        if (!server_done) switch (try w.server.next()) {
            .issue_ticket => |info| {
                try testing.expect(!saw_issue);
                saw_issue = true;
                var id_buf: [tls.ticket.max_sealed_len]u8 = undefined;
                const sealed = try ring.seal(.{
                    .psk = info.psk,
                    .nonce = @splat(0x42),
                    .ticket_age_add = 1,
                    .issued_at_ms = 1_000_000,
                    .lifetime_sec = 600,
                    .server_name = info.server_name,
                    .alpn = info.alpn,
                }, &id_buf);
                try testing.expectEqual(expected, try w.server.sendSessionTicket(.{
                    .ticket_lifetime = sealed.lifetime_sec,
                    .ticket_age_add = 1,
                    .ticket = sealed.identity,
                }));
            },
            .handshake_complete => server_done = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedServerEvent,
        };
        if (client_done and server_done and (expected != .queued or got_ticket)) break;
    }
    try testing.expect(saw_issue);
    try testing.expect(client_done);
    try testing.expect(server_done);
    if (expected == .queued) try testing.expect(got_ticket);
    try testing.expect(w.server.isConnected());
    try testing.expectEqualStrings("h2", w.server.selectedAlpn().?);
}

// RFC 8446 §4.1, §4.4.4, §4.6.1 and RFC 8449 §4 — shared HandshakeScratch
// storage carries a fragmented ClientHello, the ServerHello response, a
// fragmented server flight, the client Finished, and a queued ticket in turn.
// The 64-byte record limit fragments the flight across many records and skips
// the oversized ticket cleanly.
test "server scratch: fragmented ClientHello, flight, and ticket share storage" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 7, 7, 7, 7 }, .secret = @splat(0x66) });
    defer ring.secureZero();
    const cases = [_]struct { limit: u16, expected: Server.TicketResult }{
        .{ .limit = 512, .expected = .queued },
        .{ .limit = 64, .expected = .skipped_record_limit },
    };
    for (cases) |case| {
        var w: ResumptionWire = undefined;
        try w.init(.{ .issue_tickets = 1, .record_size_limit = case.limit });
        defer w.deinit();
        try startFragmentedClientHello(&w);
        try finishSharedScratchHandshake(&w, &ring, case.expected);
    }
}

// #271 — handshake_complete releases the worker scratch, and the extracted
// session owns everything an established connection needs: ALPN, traffic keys,
// KeyUpdate ratcheting, and ticket metadata. Poisoning and zeroing the scratch
// immediately after completion, then reusing it for a second concurrent
// handshake, must leave the first session fully intact.
// RFC 8446 §4.6.1, §4.6.3, §5.1, §5.2, §7.5.
test "client scratch: released at handshake_complete, poisonable, and reusable" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 1, 2, 3, 4 }, .secret = @splat(0xaa) });
    defer ring.secureZero();

    var shared_scratch: TransportClient.HandshakeScratch = .init;

    var w1: ResumptionWire = undefined;
    try w1.init(.{ .issue_tickets = 1, .client_scratch = &shared_scratch });
    defer w1.deinit();

    var ticket1: ?tls.ClientHandshake.SessionTicket = null;
    defer if (ticket1) |*ticket| ticket.secureZero();
    var w1_client_done = false;
    var w1_server_done = false;
    var w1_poisoned = false;
    for (0..20_000) |_| {
        w1.move();
        switch (try w1.client.next()) {
            .handshake_complete => {
                w1_client_done = true;
                try testing.expect(w1.client.isConnected());
                try testing.expectEqual(
                    @intFromPtr(&w1.client_reassembly),
                    @intFromPtr(w1.client.session.post_handshake_buf.buffer.ptr),
                );
                try testing.expectEqualStrings("h2", w1.client.selectedAlpn().?);
                // The scratch belongs to the worker again: poison it, then
                // zero it, while the established session stays live.
                @memset(std.mem.asBytes(&shared_scratch), 0xa5);
                std.crypto.secureZero(u8, std.mem.asBytes(&shared_scratch));
                w1_poisoned = true;
            },
            .new_session_ticket => |nst| {
                try testing.expect(w1_poisoned);
                ticket1 = try w1.client.deriveSessionTicket(nst);
            },
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedClientEvent,
        }
        switch (try w1.server.next()) {
            .issue_ticket => |info| {
                try testing.expectEqualStrings("ztls.server.test", info.server_name.?);
                try testing.expectEqualStrings("h2", info.alpn.?);
                var id_buf: [tls.ticket.max_sealed_len]u8 = undefined;
                const sealed = try ring.seal(.{
                    .psk = info.psk,
                    .nonce = @splat(0x42),
                    .ticket_age_add = 0x11223344,
                    .issued_at_ms = 1_000_000,
                    .lifetime_sec = 3600,
                    .server_name = info.server_name,
                    .alpn = info.alpn,
                }, &id_buf);
                const queued = try w1.server.sendSessionTicket(.{
                    .ticket_lifetime = sealed.lifetime_sec,
                    .ticket_age_add = 0x11223344,
                    .ticket = sealed.identity,
                });
                try testing.expectEqual(Server.TicketResult.queued, queued);
            },
            .handshake_complete => w1_server_done = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedServerEvent,
        }
        if (w1_client_done and w1_server_done and ticket1 != null) break;
    }
    try testing.expect(w1_poisoned);
    try testing.expect(w1_client_done and w1_server_done);
    try testing.expect(ticket1 != null);
    try testing.expectEqualStrings("ztls.server.test", ticket1.?.server_name.constSlice());
    try testing.expectEqualStrings("h2", ticket1.?.alpn_protocol.constSlice());
    try testing.expectEqual(@as(usize, 32), ticket1.?.psk.constSlice().len);
    try testing.expectEqualStrings("h2", w1.server.selectedAlpn().?);
    try w1.exchangePingPong();

    // A second concurrent client handshake reuses the same worker scratch
    // while the first connection remains open.
    var w2: ResumptionWire = undefined;
    try w2.init(.{ .client_scratch = &shared_scratch });
    defer w2.deinit();
    var w2_client_done = false;
    var w2_server_done = false;
    for (0..10_000) |_| {
        w2.move();
        if (!w2_client_done) switch (try w2.client.next()) {
            .handshake_complete => {
                w2_client_done = true;
                @memset(std.mem.asBytes(&shared_scratch), 0x5a);
                std.crypto.secureZero(u8, std.mem.asBytes(&shared_scratch));
                try testing.expectEqualStrings("h2", w2.client.selectedAlpn().?);
            },
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedClientEvent,
        };
        if (!w2_server_done) switch (try w2.server.next()) {
            .handshake_complete => w2_server_done = true,
            .need_input, .need_output, .progress => {},
            else => return error.UnexpectedServerEvent,
        };
        if (w2_client_done and w2_server_done) break;
    }
    try testing.expect(w2_client_done and w2_server_done);
    try w2.exchangePingPong();

    // The first connection still reports its ALPN and ticket metadata and can
    // still exchange application data.
    try testing.expectEqualStrings("h2", w1.client.selectedAlpn().?);
    try testing.expectEqualStrings("ztls.server.test", ticket1.?.server_name.constSlice());
    try testing.expectEqualStrings("h2", ticket1.?.alpn_protocol.constSlice());
    try w1.exchangePingPong();

    // Peer KeyUpdate(update_requested) while an old-epoch application record is
    // partially unconsumed: the update is already queued behind the pinned
    // plaintext, and its response precedes the new-epoch application record.
    try testing.expectEqual(@as(usize, "old epoch".len), try w1.server.write("old epoch"));
    w1.move();

    var ku_buf: [64]u8 = undefined;
    const ku_record = try w1.server.session.sendKeyUpdate(&ku_buf, .update_requested);
    w1.server.session.completeWrite();
    const ku_dest = w1.client.receiveBuffer();
    try testing.expect(ku_dest.len >= ku_record.len);
    @memcpy(ku_dest[0..ku_record.len], ku_record);
    w1.client.received(ku_record.len);

    try testing.expectEqual(@as(usize, "new epoch".len), try w1.server.write("new epoch"));
    w1.move();

    switch (try w1.client.next()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings("old epoch", bytes);
            w1.client.consumeApplication(3);
        },
        else => return error.UnexpectedClientEvent,
    }
    // Pinned inbound plaintext is backpressure; the queued KeyUpdate waits.
    try testing.expectEqual(@as(usize, 0), w1.client.receiveBuffer().len);
    switch (try w1.client.next()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings(" epoch", bytes);
            w1.client.consumeApplication(bytes.len);
        },
        else => return error.UnexpectedClientEvent,
    }
    switch (try w1.client.next()) {
        .key_update => |request| try testing.expectEqual(
            tls.ClientHandshake.KeyUpdateRequest.update_requested,
            request,
        ),
        else => return error.UnexpectedClientEvent,
    }
    try testing.expectEqual(TransportClient.Event.need_output, try w1.client.next());
    try testing.expect(w1.client.sendBuffer().len != 0);
    // The response is encrypted under the old TX key and ratchets our TX.
    w1.move();
    switch (try w1.server.next()) {
        .key_update => |request| try testing.expectEqual(
            tls.ClientHandshake.KeyUpdateRequest.update_not_requested,
            request,
        ),
        else => return error.UnexpectedServerEvent,
    }
    // The queued new-epoch record decrypts under the ratcheted RX key.
    switch (try w1.client.next()) {
        .application_data => |bytes| {
            try testing.expectEqualStrings("new epoch", bytes);
            w1.client.consumeApplication(bytes.len);
        },
        else => return error.UnexpectedClientEvent,
    }
    try w1.exchangePingPong();
}

// RFC 9525 §6.2.1, RFC 6066 §3, RFC 8446 §4.6.1 — an address-literal host
// verifies against an iPAddress SAN and sends no SNI, but its derived ticket
// still binds the full reference identity so another literal cannot reuse it.
test "client ticket: address-literal host omits SNI and binds the reference identity" {
    var ring: tls.ticket.KeyRing = .init(.{ .id = .{ 4, 3, 2, 1 }, .secret = @splat(0xbb) });
    defer ring.secureZero();

    var w: ResumptionWire = undefined;
    try w.init(.{
        .issue_tickets = 1,
        .host_name = "127.0.0.1",
        .now_sec = 1_800_000_000,
        .cert_der = &fixtures.server_ecdsa_ip_cert_der,
    });
    defer w.deinit();

    // RFC 6066 §3 — the first ClientHello omits server_name for a literal IP.
    switch (try w.client.next()) {
        .need_output => {},
        else => return error.UnexpectedClientEvent,
    }
    const hello_wire = w.client.sendBuffer();
    const hello_header = try frame.parseHeader(hello_wire);
    try testing.expectEqual(frame.ContentType.handshake, hello_header.content_type);
    const parsed = try tls.client_hello.parse(
        hello_wire[frame.header_len..][0..hello_header.length()],
        .{},
    );
    try testing.expect(parsed.server_name == null);

    var ticket = (try w.handshakeAndCollectTicket(
        &ring,
        1_800_000_000,
        3600,
        0x55667788,
        true,
    )).?;
    defer ticket.secureZero();
    try testing.expectEqualStrings("127.0.0.1", ticket.server_name.constSlice());
    try testing.expectEqualStrings("h2", ticket.alpn_protocol.constSlice());
    try testing.expectEqual(@as(usize, 32), ticket.psk.constSlice().len);
    try testing.expectEqualStrings("h2", w.client.selectedAlpn().?);
    try w.exchangePingPong();
}

// #271 — Client.deinit releases the scratch-owned handshake engine or the
// compact established session exactly once in every lifecycle phase, and a
// repeated deinit is harmless.
test "client deinit: mid-handshake, failed, established, and repeated" {
    // Mid-handshake: the scratch owns the live engine until deinit.
    {
        var w: ResumptionWire = undefined;
        try w.init(.{});
        defer w.deinit();
        try testing.expectEqual(TransportClient.Event.need_output, try w.client.next());
        try testing.expect(w.client.scratch != null);
        w.client.deinit();
        try testing.expectEqual(TransportClient.State.closed, w.client.state);
        try testing.expect(w.client.scratch == null);
        try testing.expectError(error.Closed, w.client.next());
        try testing.expectEqual(@as(?[]const u8, null), w.client.selectedAlpn());
        w.client.deinit();
        w.client.deinit();
    }

    // After a handshake failure, deinit still releases the scratch engine.
    {
        var w: ResumptionWire = undefined;
        try w.init(.{ .host_name = "wrong.example.com" });
        defer w.deinit();
        try testing.expectError(
            error.CertificateHostMismatch,
            w.handshakeAndCollectTicket(null, 0, 0, 0, false),
        );
        try testing.expectEqual(TransportClient.State.failed, w.client.state);
        try testing.expect(w.client.scratch != null);
        w.client.deinit();
        try testing.expectEqual(TransportClient.State.closed, w.client.state);
        try testing.expect(w.client.scratch == null);
        try testing.expectError(error.Closed, w.client.next());
        w.client.deinit();
    }

    // After establish, the compact session is live and scratch is released.
    {
        var w: ResumptionWire = undefined;
        try w.init(.{});
        defer w.deinit();
        _ = try w.handshakeAndCollectTicket(null, 0, 0, 0, false);
        try testing.expect(w.client.isConnected());
        try testing.expect(w.client.scratch == null);
        w.client.deinit();
        try testing.expectEqual(TransportClient.State.closed, w.client.state);
        try testing.expectError(error.Closed, w.client.next());
        try testing.expectEqual(@as(?[]const u8, null), w.client.selectedAlpn());
        w.client.deinit();
        w.client.deinit();
    }
}

test "client key_log emits NSS handshake and application secrets and wipes scratch" {
    const Capture = struct {
        const Self = @This();
        buf: [1024]u8 = undefined,
        len: usize = 0,
        lines: usize = 0,

        fn onWrite(ctx: *anyopaque, line: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            @memcpy(self.buf[self.len..][0..line.len], line);
            self.len += line.len;
            self.lines += 1;
        }
    };

    // Full handshake emits all four TLS 1.3 NSS lines and wipes scratch on establish.
    {
        var cap: Capture = .{};
        var w: ResumptionWire = undefined;
        try w.init(.{
            .key_log = .{ .context = &cap, .write = Capture.onWrite },
        });
        defer w.deinit();
        _ = try w.handshakeAndCollectTicket(null, 0, 0, 0, false);

        const out = cap.buf[0..cap.len];
        try testing.expectEqual(@as(usize, 4), cap.lines);
        const cr_hex = "3131313131313131313131313131313131313131313131313131313131313131";
        try testing.expect(
            std.mem.find(u8, out, "CLIENT_HANDSHAKE_TRAFFIC_SECRET " ++ cr_hex ++ " ") != null,
        );
        try testing.expect(
            std.mem.find(u8, out, "SERVER_HANDSHAKE_TRAFFIC_SECRET " ++ cr_hex ++ " ") != null,
        );
        try testing.expect(
            std.mem.find(u8, out, "CLIENT_TRAFFIC_SECRET_0 " ++ cr_hex ++ " ") != null,
        );
        try testing.expect(
            std.mem.find(u8, out, "SERVER_TRAFFIC_SECRET_0 " ++ cr_hex ++ " ") != null,
        );
        // Retained secrets in scratch were wiped at establish.
        try testing.expectEqual(@as(u8, 0), w.client_scratch.traffic_secrets.len);
        try testing.expect(w.client_scratch.traffic_secrets.client_handshake == null);
        try testing.expect(w.client_scratch.traffic_secrets.client_application == null);
    }

    // Mid-handshake certificate failure still exports handshake secrets so Wireshark
    // can decrypt the encrypted Certificate / alert flight.
    {
        var cap: Capture = .{};
        var w: ResumptionWire = undefined;
        try w.init(.{
            .host_name = "wrong.example.com",
            .key_log = .{ .context = &cap, .write = Capture.onWrite },
        });
        defer w.deinit();
        try testing.expectError(
            error.CertificateHostMismatch,
            w.handshakeAndCollectTicket(null, 0, 0, 0, false),
        );
        const out = cap.buf[0..cap.len];
        try testing.expect(std.mem.find(u8, out, "CLIENT_HANDSHAKE_TRAFFIC_SECRET ") != null);
        try testing.expect(std.mem.find(u8, out, "SERVER_HANDSHAKE_TRAFFIC_SECRET ") != null);
        // Failure wipes the retained traffic secrets and clears the key-log
        // latch instead of leaving live secrets in the pooled scratch.
        try testing.expectEqual(@as(u8, 0), w.client_scratch.traffic_secrets.len);
        try testing.expect(w.client_scratch.traffic_secrets.client_handshake == null);
        try testing.expect(w.client_scratch.traffic_secrets.server_handshake == null);
        try testing.expect(w.client_scratch.traffic_secrets.client_application == null);
        try testing.expect(w.client_scratch.traffic_secrets.server_application == null);
        try testing.expect(w.client_scratch.key_log == null);
    }

    // Passing uninitialized (0xaa-filled) HandshakeScratch with key_log == null
    // must never touch `scratch.traffic_secrets` at establish or deinit.
    {
        var w: ResumptionWire = undefined;
        @memset(std.mem.asBytes(&w.client_scratch), 0xaa);
        try w.init(.{});
        defer w.deinit();
        _ = try w.handshakeAndCollectTicket(null, 0, 0, 0, false);
        try testing.expect(w.client.isConnected());
    }
}

test "anchors: addSystemCerts and loadSystem load host trust store without std.Io" {
    // Missing file reports FileNotFound cleanly.
    var empty_bundle: Certificate.Bundle = .empty;
    defer empty_bundle.deinit(testing.allocator);
    try testing.expectError(
        error.FileNotFound,
        anchors.addCertsFromFile(
            &empty_bundle,
            testing.allocator,
            "/nonexistent-ca-bundle-xyz.pem",
            1_790_000_000,
        ),
    );

    // Host OS trust store loads without std.Io on Linux/macOS.
    var bundle = anchors.loadSystem(
        testing.allocator,
        1_790_000_000,
        .{},
    ) catch |err| switch (err) {
        error.TrustStoreUnavailable, error.UnsupportedPlatform => return error.SkipZigTest,
        else => return err,
    };
    defer bundle.deinit(testing.allocator);
    try testing.expect(bundle.bytes.items.len > 0);
}
