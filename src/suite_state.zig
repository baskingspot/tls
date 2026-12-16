//! Hash-parameterized TLS 1.3 traffic-secret state shared by client and server.

const std = @import("std");
const crypto = std.crypto;
const mem = std.mem;

const sha2 = @import("crypto").sha2;

const aead = @import("aead.zig");
const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const hkdf = @import("hkdf.zig");
const RecordLayer = @import("RecordLayer.zig");

pub const Sha256 = sha2.Sha256;
pub const Sha384 = sha2.Sha384;

fn ratchetSecret(comptime Hkdf: type, secret: *Hkdf.TrafficSecret) void {
    var next = Hkdf.nextTrafficSecret(secret.*);
    defer next.secureZero();
    secret.secureZero();
    secret.* = next;
}

pub fn HashArm(comptime Hkdf_: type, comptime Hash: type) type {
    return struct {
        const Self = @This();
        pub const Hkdf = Hkdf_;

        transcript: Hash,
        aead: CipherSuite,
        handshake_secret: Hkdf.Prk = undefined,
        client_finished_key: Hkdf.FinishedKey = undefined,
        server_finished_key: Hkdf.FinishedKey = undefined,
        /// RFC 8446 §7.1 handshake traffic secrets, retained for a caller that
        /// derives its own protection (QUIC, or the record adapter outside the
        /// core). The record path builds its layers from these and never reads
        /// them again; the step core hands them out.
        client_hs_secret: Hkdf.TrafficSecret = undefined,
        server_hs_secret: Hkdf.TrafficSecret = undefined,
        client_app_secret: Hkdf.TrafficSecret = undefined,
        server_app_secret: Hkdf.TrafficSecret = undefined,
        /// RFC 8446 §7.5 — resumption_master_secret, derived from the master
        /// secret and the transcript through the client Finished. Retained
        /// post-handshake so either role can derive per-ticket PSKs from
        /// NewSessionTicket nonces. NOT in the forgetHandshakeSecrets range.
        resumption_master: Hkdf.Prk = undefined,
        resumption_master_valid: bool,

        /// An arm for the negotiated suite with the transcript started and
        /// every derived secret unset. `installHandshakeArm` fills the
        /// handshake secret from the key exchange.
        pub fn init(transcript: Hash, cipher: CipherSuite) Self {
            return .{
                .transcript = transcript,
                .aead = cipher,
                .handshake_secret = undefined,
                .client_finished_key = undefined,
                .server_finished_key = undefined,
                .client_hs_secret = undefined,
                .server_hs_secret = undefined,
                .client_app_secret = undefined,
                .server_app_secret = undefined,
                .resumption_master = undefined,
                .resumption_master_valid = false,
            };
        }

        pub inline fn secureZero(self: *Self) void {
            crypto.secureZero(u8, mem.asBytes(self));
        }

        pub fn forgetHandshakeSecrets(self: *Self) void {
            // These three values are only needed through Finished verification
            // and application-secret derivation. Keep them adjacent so they can
            // be wiped with one volatile zeroing operation instead of three
            // separate calls.
            //
            // The offset checks make the layout dependency explicit: if someone
            // inserts a field into this range later, the build fails rather than
            // silently leaving part of the handshake secret state uncleared.
            comptime {
                const handshake_end = @offsetOf(Self, "handshake_secret") +
                    @sizeOf(Hkdf.Prk);
                const client_finished_end = @offsetOf(Self, "client_finished_key") +
                    @sizeOf(Hkdf.FinishedKey);
                if (@offsetOf(Self, "client_finished_key") != handshake_end)
                    @compileError("handshake secrets must stay contiguous");
                if (@offsetOf(Self, "server_finished_key") != client_finished_end)
                    @compileError("handshake secrets must stay contiguous");
            }

            const start = @offsetOf(Self, "handshake_secret");
            const end = @offsetOf(Self, "server_finished_key") + @sizeOf(Hkdf.FinishedKey);
            crypto.secureZero(u8, mem.asBytes(self)[start..end]);
            // Handshake traffic secrets are handshake-scoped too.
            self.client_hs_secret.secureZero();
            self.server_hs_secret.secureZero();
        }

        pub fn forgetResumptionMaster(self: *Self) void {
            self.resumption_master.secureZero();
            self.resumption_master_valid = false;
        }

        pub fn ratchetClientSecret(self: *Self) void {
            ratchetSecret(Hkdf, &self.client_app_secret);
        }

        pub fn ratchetServerSecret(self: *Self) void {
            ratchetSecret(Hkdf, &self.server_app_secret);
        }

        pub fn ratchetClientTx(self: *Self) aead.Error!RecordLayer.Tx {
            var next_secret = Hkdf.nextTrafficSecret(self.client_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeTxRecordLayer(self.aead, next_secret);
            self.client_app_secret.secureZero();
            self.client_app_secret = next_secret;
            return layer;
        }

        pub fn ratchetClientRx(self: *Self) aead.Error!RecordLayer.Rx {
            var next_secret = Hkdf.nextTrafficSecret(self.client_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeRxRecordLayer(self.aead, next_secret);
            self.client_app_secret.secureZero();
            self.client_app_secret = next_secret;
            return layer;
        }

        pub fn ratchetServerTx(self: *Self) aead.Error!RecordLayer.Tx {
            var next_secret = Hkdf.nextTrafficSecret(self.server_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeTxRecordLayer(self.aead, next_secret);
            self.server_app_secret.secureZero();
            self.server_app_secret = next_secret;
            return layer;
        }

        pub fn ratchetServerRx(self: *Self) aead.Error!RecordLayer.Rx {
            var next_secret = Hkdf.nextTrafficSecret(self.server_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeRxRecordLayer(self.aead, next_secret);
            self.server_app_secret.secureZero();
            self.server_app_secret = next_secret;
            return layer;
        }

        pub fn clientAppKey(self: *const Self) aead.Aead {
            return Hkdf.trafficKeyAead(self.aead, self.client_app_secret);
        }

        pub fn serverAppKey(self: *const Self) aead.Aead {
            return Hkdf.trafficKeyAead(self.aead, self.server_app_secret);
        }
    };
}

/// The two RFC 8446 §7.1 application traffic secrets an established session
/// retains for KeyUpdate ratcheting. 98 bytes with the suite tag, against
/// Suite's full transcript and handshake-secret state.
pub fn AppArm(comptime Hkdf_: type) type {
    return struct {
        const Self = @This();
        pub const Hkdf = Hkdf_;

        client_app_secret: Hkdf.TrafficSecret = undefined,
        server_app_secret: Hkdf.TrafficSecret = undefined,

        pub inline fn secureZero(self: *Self) void {
            crypto.secureZero(u8, mem.asBytes(self));
        }

        pub fn ratchetClientRx(self: *Self, suite: CipherSuite) aead.Error!RecordLayer.Rx {
            var next_secret = Hkdf.nextTrafficSecret(self.client_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeRxRecordLayer(suite, next_secret);
            self.client_app_secret.secureZero();
            self.client_app_secret = next_secret;
            return layer;
        }

        pub fn ratchetServerTx(self: *Self, suite: CipherSuite) aead.Error!RecordLayer.Tx {
            var next_secret = Hkdf.nextTrafficSecret(self.server_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeTxRecordLayer(suite, next_secret);
            self.server_app_secret.secureZero();
            self.server_app_secret = next_secret;
            return layer;
        }
    };
}

pub const AppSecrets = union(CipherSuite) {
    aes_128_gcm_sha256: AppArm(hkdf.HkdfSha256),
    chacha20_poly1305_sha256: AppArm(hkdf.HkdfSha256),
    aes_256_gcm_sha384: AppArm(hkdf.HkdfSha384),

    pub fn suite(self: *const AppSecrets) CipherSuite {
        return switch (self.*) {
            .aes_128_gcm_sha256 => .aes_128_gcm_sha256,
            .chacha20_poly1305_sha256 => .chacha20_poly1305_sha256,
            .aes_256_gcm_sha384 => .aes_256_gcm_sha384,
        };
    }

    pub fn secureZero(self: *AppSecrets) void {
        switch (self.*) {
            inline else => |*arm| arm.secureZero(),
        }
    }

    pub fn clientSecretBytes(self: *const AppSecrets) []const u8 {
        return switch (self.*) {
            inline else => |*arm| &arm.client_app_secret.data,
        };
    }

    pub fn serverSecretBytes(self: *const AppSecrets) []const u8 {
        return switch (self.*) {
            inline else => |*arm| &arm.server_app_secret.data,
        };
    }

    pub fn ratchetClientRx(self: *AppSecrets) aead.Error!RecordLayer.Rx {
        return switch (self.*) {
            inline else => |*arm| arm.ratchetClientRx(self.suite()),
        };
    }

    pub fn ratchetServerTx(self: *AppSecrets) aead.Error!RecordLayer.Tx {
        return switch (self.*) {
            inline else => |*arm| arm.ratchetServerTx(self.suite()),
        };
    }
};

/// The connected client's application traffic secrets plus the RFC 8446 §7.5
/// resumption master secret, which a client needs after the handshake to
/// derive a PSK from each post-handshake NewSessionTicket (§4.6.1).
pub fn ClientAppArm(comptime Hkdf_: type) type {
    return struct {
        const Self = @This();
        pub const Hkdf = Hkdf_;

        client_app_secret: Hkdf.TrafficSecret = undefined,
        server_app_secret: Hkdf.TrafficSecret = undefined,
        resumption_master: Hkdf.Prk = undefined,
        resumption_master_valid: bool,

        pub inline fn secureZero(self: *Self) void {
            crypto.secureZero(u8, mem.asBytes(self));
        }

        /// RFC 8446 §7.2 — the client's own send traffic secret ratchets when
        /// it answers or initiates a KeyUpdate (§4.6.3).
        pub fn ratchetClientTx(self: *Self, suite: CipherSuite) aead.Error!RecordLayer.Tx {
            var next_secret = Hkdf.nextTrafficSecret(self.client_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeTxRecordLayer(suite, next_secret);
            self.client_app_secret.secureZero();
            self.client_app_secret = next_secret;
            return layer;
        }

        /// RFC 8446 §7.2 — the peer server's traffic secret is this client's
        /// receive secret, ratcheted when the server sends a KeyUpdate.
        pub fn ratchetServerRx(self: *Self, suite: CipherSuite) aead.Error!RecordLayer.Rx {
            var next_secret = Hkdf.nextTrafficSecret(self.server_app_secret);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeRxRecordLayer(suite, next_secret);
            self.server_app_secret.secureZero();
            self.server_app_secret = next_secret;
            return layer;
        }

        /// RFC 8446 §4.6.1, §7.5 — per-ticket PSK derived from the retained
        /// resumption_master_secret and the ticket nonce.
        pub fn resumptionPsk(
            self: *const Self,
            nonce: []const u8,
            out: []u8,
        ) error{NoResumptionSecret}!void {
            if (!self.resumption_master_valid) return error.NoResumptionSecret;
            var key: Hkdf.Keyed = .init(&self.resumption_master.data);
            defer key.secureZero();
            Hkdf.expandLabelKeyed(out[0..Hkdf.prk_len], "resumption", nonce, &key);
        }
    };
}

/// The two application traffic secrets and the resumption master secret a
/// connected client retains for KeyUpdate ratcheting and NewSessionTicket
/// derivation. 148 bytes with the suite tag, against the full client Suite.
pub const ClientAppSecrets = union(CipherSuite) {
    aes_128_gcm_sha256: ClientAppArm(hkdf.HkdfSha256),
    chacha20_poly1305_sha256: ClientAppArm(hkdf.HkdfSha256),
    aes_256_gcm_sha384: ClientAppArm(hkdf.HkdfSha384),

    pub fn suite(self: *const ClientAppSecrets) CipherSuite {
        return switch (self.*) {
            .aes_128_gcm_sha256 => .aes_128_gcm_sha256,
            .chacha20_poly1305_sha256 => .chacha20_poly1305_sha256,
            .aes_256_gcm_sha384 => .aes_256_gcm_sha384,
        };
    }

    pub fn secureZero(self: *ClientAppSecrets) void {
        switch (self.*) {
            inline else => |*arm| arm.secureZero(),
        }
    }

    pub fn clientSecretBytes(self: *const ClientAppSecrets) []const u8 {
        return switch (self.*) {
            inline else => |*arm| &arm.client_app_secret.data,
        };
    }

    pub fn serverSecretBytes(self: *const ClientAppSecrets) []const u8 {
        return switch (self.*) {
            inline else => |*arm| &arm.server_app_secret.data,
        };
    }

    pub fn ratchetClientTx(self: *ClientAppSecrets) aead.Error!RecordLayer.Tx {
        return switch (self.*) {
            inline else => |*arm| arm.ratchetClientTx(self.suite()),
        };
    }

    pub fn ratchetServerRx(self: *ClientAppSecrets) aead.Error!RecordLayer.Rx {
        return switch (self.*) {
            inline else => |*arm| arm.ratchetServerRx(self.suite()),
        };
    }

    pub fn resumptionPsk(
        self: *const ClientAppSecrets,
        nonce: []const u8,
        out: []u8,
    ) error{NoResumptionSecret}!void {
        return switch (self.*) {
            inline else => |*arm| arm.resumptionPsk(nonce, out),
        };
    }
};

/// The unified handshake suite state: transcript plus key schedule, for both
/// roles. The client starts in `buffering` because the hash is unknown until
/// ServerHello; the server picks an arm at ClientHello and never buffers.
pub const Suite = union(enum) {
    /// Pre-ServerHello: run both candidate transcript hashes and keep the one
    /// the chosen suite uses. RFC 8446 §4.4.1 permits deferring the transcript
    /// until the hash is selected.
    ///
    /// Client-only. A server picks its arm at ClientHello and never buffers, so
    /// every server switch over this union carries `else => unreachable`; a
    /// server that reaches `buffering` is a bug, not a supported state. Extend
    /// buffering to the server by removing those arms, not by ignoring them.
    pub const Buffering = struct {
        sha256: Sha256,
        sha384: Sha384,

        pub fn init() Buffering {
            return .{ .sha256 = .init(.{}), .sha384 = .init(.{}) };
        }
    };

    buffering: Buffering,
    sha256: HashArm(hkdf.HkdfSha256, Sha256),
    sha384: HashArm(hkdf.HkdfSha384, Sha384),

    /// A function, not a constant: libcrypto hash init cannot run at comptime.
    pub fn init() Suite {
        return .{ .buffering = .init() };
    }

    pub fn secureZero(self: *Suite) void {
        switch (self.*) {
            .buffering => {},
            inline .sha256, .sha384 => |*s| s.secureZero(),
        }
    }

    pub fn forgetResumptionMaster(self: *Suite) void {
        switch (self.*) {
            .buffering => {},
            inline .sha256, .sha384 => |*s| s.forgetResumptionMaster(),
        }
    }

    /// Feed one handshake message into the running transcript hash.
    /// RFC 8446 §4.4.1. While buffering, both candidate hashes are fed.
    pub fn update(self: *Suite, msg: []const u8) void {
        switch (self.*) {
            .buffering => |*b| {
                b.sha256.update(msg);
                b.sha384.update(msg);
            },
            inline .sha256, .sha384 => |*s| s.transcript.update(msg),
        }
    }

    pub fn ratchetClientSecret(self: *Suite) void {
        switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.ratchetClientSecret(),
        }
    }

    pub fn ratchetServerSecret(self: *Suite) void {
        switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.ratchetServerSecret(),
        }
    }

    pub fn ratchetClientTx(self: *Suite) aead.Error!RecordLayer.Tx {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.ratchetClientTx(),
        };
    }

    pub fn ratchetClientRx(self: *Suite) aead.Error!RecordLayer.Rx {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.ratchetClientRx(),
        };
    }

    pub fn ratchetServerTx(self: *Suite) aead.Error!RecordLayer.Tx {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.ratchetServerTx(),
        };
    }

    pub fn ratchetServerRx(self: *Suite) aead.Error!RecordLayer.Rx {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.ratchetServerRx(),
        };
    }

    pub fn clientAppKey(self: *const Suite) aead.Aead {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.clientAppKey(),
        };
    }

    pub fn serverAppKey(self: *const Suite) aead.Aead {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*s| s.serverAppKey(),
        };
    }

    /// Copy the client's two application traffic secrets, the resumption
    /// master secret, and the suite tag into the compact post-extraction state.
    pub fn clientAppSecrets(self: *const Suite) ClientAppSecrets {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256 => |*arm| blk: {
                const secrets: ClientAppArm(hkdf.HkdfSha256) = .{
                    .client_app_secret = arm.client_app_secret,
                    .server_app_secret = arm.server_app_secret,
                    .resumption_master = arm.resumption_master,
                    .resumption_master_valid = arm.resumption_master_valid,
                };
                break :blk switch (arm.aead) {
                    .aes_128_gcm_sha256 => .{ .aes_128_gcm_sha256 = secrets },
                    .chacha20_poly1305_sha256 => .{ .chacha20_poly1305_sha256 = secrets },
                    .aes_256_gcm_sha384 => unreachable,
                };
            },
            inline .sha384 => |*arm| .{ .aes_256_gcm_sha384 = .{
                .client_app_secret = arm.client_app_secret,
                .server_app_secret = arm.server_app_secret,
                .resumption_master = arm.resumption_master,
                .resumption_master_valid = arm.resumption_master_valid,
            } },
        };
    }

    /// Copy only the two application traffic secrets and the suite tag into
    /// the compact post-extraction state.
    pub fn appSecrets(self: *const Suite) AppSecrets {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256 => |*arm| blk: {
                const app_arm: AppArm(hkdf.HkdfSha256) = .{
                    .client_app_secret = arm.client_app_secret,
                    .server_app_secret = arm.server_app_secret,
                };
                break :blk switch (arm.aead) {
                    .aes_128_gcm_sha256 => .{ .aes_128_gcm_sha256 = app_arm },
                    .chacha20_poly1305_sha256 => .{ .chacha20_poly1305_sha256 = app_arm },
                    .aes_256_gcm_sha384 => unreachable,
                };
            },
            inline .sha384 => |*arm| .{ .aes_256_gcm_sha384 = .{
                .client_app_secret = arm.client_app_secret,
                .server_app_secret = arm.server_app_secret,
            } },
        };
    }
};

// RFC 8446 §7.1 — erase obsolete handshake secrets.
// Retain live traffic and resumption secrets until full cleanup.
test "secret lifecycle preserves live epochs and clears owned secret fields" {
    const testing = std.testing;
    inline for (.{
        .{ hkdf.HkdfSha256, Sha256, CipherSuite.aes_128_gcm_sha256 },
        .{ hkdf.HkdfSha384, Sha384, CipherSuite.aes_256_gcm_sha384 },
    }) |parameters| {
        var arm: HashArm(parameters[0], parameters[1]) = .{
            .transcript = .init(.{}),
            .aead = parameters[2],
            .handshake_secret = .init(@splat(0xa5)),
            .client_finished_key = .init(@splat(0xa5)),
            .server_finished_key = .init(@splat(0xa5)),
            .client_app_secret = .init(@splat(0xa5)),
            .server_app_secret = .init(@splat(0xa5)),
            .resumption_master = .init(@splat(0xa5)),
            .resumption_master_valid = true,
        };
        const transcript = arm.transcript.peek();
        const obsolete = .{ "handshake_secret", "client_finished_key", "server_finished_key" };
        const retained = .{ "client_app_secret", "server_app_secret", "resumption_master" };
        arm.forgetHandshakeSecrets();
        inline for (obsolete) |field|
            try testing.expect(mem.allEqual(u8, &@field(arm, field).data, 0));
        inline for (retained) |field|
            try testing.expect(mem.allEqual(u8, &@field(arm, field).data, 0xa5));
        try testing.expect(arm.resumption_master_valid);
        try testing.expectEqual(parameters[2], arm.aead);
        try testing.expectEqualSlices(u8, &transcript, &arm.transcript.peek());
        arm.forgetResumptionMaster();
        try testing.expect(mem.allEqual(u8, &arm.resumption_master.data, 0));
        try testing.expect(!arm.resumption_master_valid);
        try testing.expect(mem.allEqual(u8, &arm.client_app_secret.data, 0xa5));
        try testing.expect(mem.allEqual(u8, &arm.server_app_secret.data, 0xa5));
        arm.secureZero();
        inline for (obsolete ++ retained) |field|
            try testing.expect(mem.allEqual(u8, &@field(arm, field).data, 0));
        try testing.expect(!arm.resumption_master_valid);
    }
}

// RFC 8446 §7.1, §7.2 — extraction copies only the two application traffic
// secrets, and a KeyUpdate ratchet advances only the selected epoch.
test "AppSecrets: compact copy of application traffic secrets ratchets independently" {
    const testing = std.testing;
    const suite: Suite = .{ .sha256 = .{
        .transcript = .init(.{}),
        .aead = .aes_128_gcm_sha256,
        .client_app_secret = .init(@splat(0x66)),
        .server_app_secret = .init(@splat(0x77)),
        .resumption_master_valid = true,
    } };
    try testing.expectEqual(@as(usize, 98), @sizeOf(AppSecrets));
    var app = suite.appSecrets();
    defer app.secureZero();
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, app.suite());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x66)), app.clientSecretBytes());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x77)), app.serverSecretBytes());

    var rx = try app.ratchetClientRx();
    defer rx.deinit();
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x77)), app.serverSecretBytes());
    try testing.expect(!mem.eql(u8, app.clientSecretBytes(), &@as([32]u8, @splat(0x66))));
    // The full suite keeps the pre-extraction secret; AppSecrets owns a copy.
    try testing.expectEqualSlices(
        u8,
        &@as([32]u8, @splat(0x66)),
        &suite.sha256.client_app_secret.data,
    );
}

// RFC 8446 §7.1, §7.2, §7.5 — the client's extracted application secrets ratchet
// each direction independently and derive ticket PSKs from the retained
// resumption master secret.
test "ClientAppSecrets: compact copy ratchets both directions and derives ticket PSKs" {
    const testing = std.testing;
    const arm: HashArm(hkdf.HkdfSha256, Sha256) = .{
        .transcript = .init(.{}),
        .aead = .aes_128_gcm_sha256,
        .client_app_secret = .init(@splat(0x66)),
        .server_app_secret = .init(@splat(0x77)),
        .resumption_master = .init(@splat(0x88)),
        .resumption_master_valid = true,
    };
    const suite: Suite = .{ .sha256 = arm };
    try testing.expectEqual(@as(usize, 148), @sizeOf(ClientAppSecrets));
    var app = suite.clientAppSecrets();
    defer app.secureZero();
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, app.suite());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x66)), app.clientSecretBytes());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x77)), app.serverSecretBytes());

    // A ticket PSK matches HKDF-Expand-Label over the retained resumption
    // master secret.
    var expected_psk: [48]u8 = undefined;
    defer crypto.secureZero(u8, &expected_psk);
    {
        var key: hkdf.HkdfSha256.Keyed = .init(&arm.resumption_master.data);
        defer key.secureZero();
        hkdf.HkdfSha256.expandLabelKeyed(
            expected_psk[0..hkdf.HkdfSha256.prk_len],
            "resumption",
            "nonce",
            &key,
        );
    }
    var from_app: [48]u8 = undefined;
    defer crypto.secureZero(u8, &from_app);
    try app.resumptionPsk("nonce", &from_app);
    try testing.expectEqualSlices(u8, &expected_psk, &from_app);

    // An invalid master refuses ticket derivation instead of deriving garbage.
    app.aes_128_gcm_sha256.resumption_master_valid = false;
    try testing.expectError(error.NoResumptionSecret, app.resumptionPsk("nonce", &from_app));

    // Both ratchets advance only their own direction.
    var rx = try app.ratchetServerRx();
    defer rx.deinit();
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x66)), app.clientSecretBytes());
    try testing.expect(!mem.eql(u8, app.serverSecretBytes(), &@as([32]u8, @splat(0x77))));
    var tx = try app.ratchetClientTx();
    defer tx.deinit();
    try testing.expect(!mem.eql(u8, app.clientSecretBytes(), &@as([32]u8, @splat(0x66))));
}
