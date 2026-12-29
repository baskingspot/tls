//! Hash-parameterized TLS 1.3 traffic-secret state shared by client and server.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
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

        /// Handshake-epoch secrets, live from ServerHello until the
        /// application secrets are derived. Finished keys belong to this
        /// epoch: the client uses its own before the epoch closes, and the
        /// server derives its copy from the retained handshake traffic secret.
        pub const Handshake = struct {
            handshake_secret: Hkdf.Prk = undefined,
            client_hs_secret: Hkdf.TrafficSecret = undefined,
            server_hs_secret: Hkdf.TrafficSecret = undefined,
            client_finished_key: Hkdf.FinishedKey = undefined,
            server_finished_key: Hkdf.FinishedKey = undefined,
        };

        /// Application-epoch secrets. Until `deriveResumptionMaster` runs,
        /// `resumption_master` holds the RFC 8446 §7.1 master secret it is
        /// derived from, and `resumption_master_valid` is false.
        /// The handshake traffic secrets stay until `forgetHandshakeSecrets`
        /// so the step core can still hand them out while the server awaits
        /// the client flight and derives the client Finished key from them.
        pub const Application = struct {
            client_app_secret: Hkdf.TrafficSecret = undefined,
            server_app_secret: Hkdf.TrafficSecret = undefined,
            resumption_master: Hkdf.Prk = undefined,
            exporter_master: Hkdf.Prk = undefined,
            resumption_master_valid: bool,
            client_hs_secret: Hkdf.TrafficSecret = undefined,
            server_hs_secret: Hkdf.TrafficSecret = undefined,

            pub const empty: Application = .{
                .client_app_secret = undefined,
                .server_app_secret = undefined,
                .resumption_master = undefined,
                .resumption_master_valid = false,
                .client_hs_secret = undefined,
                .server_hs_secret = undefined,
            };
        };

        pub const Epoch = union(enum) {
            handshake: Handshake,
            application: Application,
        };

        transcript: Hash,
        aead: CipherSuite,
        epoch: Epoch,

        /// An arm for the negotiated suite with the transcript started and
        /// every derived secret unset. `deriveHandshake` fills the handshake
        /// epoch from the key exchange.
        pub fn init(transcript: Hash, cipher: CipherSuite) Self {
            return .{
                .transcript = transcript,
                .aead = cipher,
                .epoch = .{ .handshake = .{} },
            };
        }

        pub inline fn secureZero(self: *Self) void {
            crypto.secureZero(u8, mem.asBytes(self));
        }

        fn handshakeEpoch(self: *Self) *Handshake {
            return switch (self.epoch) {
                .handshake => |*handshake| handshake,
                .application => unreachable,
            };
        }

        pub fn applicationEpoch(self: *const Self) *const Application {
            return switch (self.epoch) {
                .application => |*application| application,
                .handshake => unreachable,
            };
        }

        fn applicationMutable(self: *Self) *Application {
            return switch (self.epoch) {
                .application => |*application| application,
                .handshake => unreachable,
            };
        }

        /// RFC 8446 §7.1 — derive the handshake traffic secrets and both
        /// RFC 8446 §4.4.4 Finished keys from the key-exchange shared secret.
        pub fn deriveHandshake(self: *Self, psk: ?[]const u8, dhe: []const u8) void {
            self.epoch = .{ .handshake = .{} };
            const handshake = self.handshakeEpoch();
            handshake.handshake_secret = Hkdf.handshakeSecretFor(psk, dhe);
            const th: Hkdf.TranscriptHash = .init(self.transcript.peek());
            var handshake_key: Hkdf.Keyed = .init(&handshake.handshake_secret.data);
            defer handshake_key.secureZero();
            handshake.client_hs_secret = Hkdf.deriveSecretKeyed(
                &handshake_key,
                "c hs traffic",
                &th,
            );
            handshake.server_hs_secret = Hkdf.deriveSecretKeyed(
                &handshake_key,
                "s hs traffic",
                &th,
            );
            var server_key: Hkdf.Keyed = .init(&handshake.server_hs_secret.data);
            defer server_key.secureZero();
            Hkdf.finishedKeyKeyed(&server_key, &handshake.server_finished_key);
            var client_key: Hkdf.Keyed = .init(&handshake.client_hs_secret.data);
            defer client_key.secureZero();
            Hkdf.finishedKeyKeyed(&client_key, &handshake.client_finished_key);
        }

        pub fn clientHandshakeSecret(self: *const Self) *const Hkdf.TrafficSecret {
            return switch (self.epoch) {
                .handshake => |*handshake| &handshake.client_hs_secret,
                .application => |*application| &application.client_hs_secret,
            };
        }

        pub fn serverHandshakeSecret(self: *const Self) *const Hkdf.TrafficSecret {
            return switch (self.epoch) {
                .handshake => |*handshake| &handshake.server_hs_secret,
                .application => |*application| &application.server_hs_secret,
            };
        }

        /// RFC 8446 §4.4.4 — the client Finished key. The handshake epoch
        /// stores it; after the epoch switch it is re-derived from the
        /// retained client handshake traffic secret (one Expand-Label).
        pub fn clientFinishedKey(self: *const Self) Hkdf.FinishedKey {
            return switch (self.epoch) {
                .handshake => |*handshake| handshake.client_finished_key,
                .application => |*application| Hkdf.finishedKey(
                    application.client_hs_secret,
                ),
            };
        }

        /// RFC 8446 §4.4.4 — the server Finished key. The handshake epoch
        /// stores it; after the epoch switch it is re-derived from the
        /// retained server handshake traffic secret.
        pub fn serverFinishedKey(self: *const Self) Hkdf.FinishedKey {
            return switch (self.epoch) {
                .handshake => |*handshake| handshake.server_finished_key,
                .application => |*application| Hkdf.finishedKey(
                    application.server_hs_secret,
                ),
            };
        }

        /// RFC 8446 §7.1 — derive c ap traffic / s ap traffic from the
        /// transcript through the server Finished and close the handshake
        /// epoch. The master secret stays in `resumption_master` until
        /// `deriveResumptionMaster` replaces it.
        pub fn deriveApplicationSecrets(self: *Self, transcript_hash: []const u8) void {
            const handshake = self.handshakeEpoch();
            var bytes: [Hkdf.prk_len]u8 = undefined;
            @memcpy(&bytes, transcript_hash[0..Hkdf.prk_len]);
            const transcript: Hkdf.TranscriptHash = .init(bytes);
            var master = Hkdf.masterSecret(handshake.handshake_secret);
            defer master.secureZero();
            var key: Hkdf.Keyed = .init(&master.data);
            defer key.secureZero();
            var application: Application = .{
                .client_app_secret = Hkdf.deriveSecretKeyed(
                    &key,
                    "c ap traffic",
                    &transcript,
                ),
                .server_app_secret = Hkdf.deriveSecretKeyed(
                    &key,
                    "s ap traffic",
                    &transcript,
                ),
                .resumption_master = master,
                .exporter_master = Hkdf.deriveSecretKeyed(&key, "exp master", &transcript),
                .resumption_master_valid = false,
                .client_hs_secret = handshake.client_hs_secret,
                .server_hs_secret = handshake.server_hs_secret,
            };
            // Wipe the closing handshake epoch before the union is overwritten.
            crypto.secureZero(u8, mem.asBytes(handshake));
            self.epoch = .{ .application = application };
            crypto.secureZero(u8, mem.asBytes(&application));
        }

        /// RFC 8446 §7.1 — resumption_master_secret over the transcript
        /// through the client Finished. Replaces the master secret the
        /// application epoch was installed with.
        pub fn deriveResumptionMaster(self: *Self) void {
            const application = self.applicationMutable();
            assert(!application.resumption_master_valid);
            const transcript: Hkdf.TranscriptHash = .init(self.transcript.peek());
            var key: Hkdf.Keyed = .init(&application.resumption_master.data);
            defer key.secureZero();
            application.resumption_master = Hkdf.deriveSecretKeyed(
                &key,
                "res master",
                &transcript,
            );
            application.resumption_master_valid = true;
        }

        pub fn resumptionMasterValid(self: *const Self) bool {
            return switch (self.epoch) {
                .handshake => false,
                .application => |*application| application.resumption_master_valid,
            };
        }

        pub fn resumptionMasterPrk(self: *const Self) *const Hkdf.Prk {
            return &self.applicationEpoch().resumption_master;
        }

        pub fn resumptionPsk(
            self: *const Self,
            nonce: []const u8,
            out: []u8,
        ) error{NoResumptionSecret}!void {
            const application = switch (self.epoch) {
                .application => |*value| value,
                .handshake => return error.NoResumptionSecret,
            };
            if (!application.resumption_master_valid) return error.NoResumptionSecret;
            var key: Hkdf.Keyed = .init(&application.resumption_master.data);
            defer key.secureZero();
            Hkdf.expandLabelKeyed(out[0..Hkdf.prk_len], "resumption", nonce, &key);
        }

        /// RFC 8446 §7.5 — regular exporters require the application epoch.
        pub fn exportKeyingMaterial(
            self: *const Self,
            label: []const u8,
            context: ?[]const u8,
            out: []u8,
        ) hkdf.ExportError!void {
            return switch (self.epoch) {
                .handshake => error.NotConnected,
                .application => |application| Hkdf.exportKeyingMaterial(
                    application.exporter_master,
                    label,
                    context,
                    out,
                ),
            };
        }

        pub fn clientAppSecret(self: *const Self) *const Hkdf.TrafficSecret {
            return &self.applicationEpoch().client_app_secret;
        }

        pub fn serverAppSecret(self: *const Self) *const Hkdf.TrafficSecret {
            return &self.applicationEpoch().server_app_secret;
        }

        pub fn forgetHandshakeSecrets(self: *Self) void {
            switch (self.epoch) {
                // The whole handshake epoch is handshake-scoped: wipe it in
                // one volatile zeroing operation.
                .handshake => |*handshake| crypto.secureZero(u8, mem.asBytes(handshake)),
                // The application epoch retains handshake traffic secrets
                // until the client Finished completes; wipe them now.
                .application => |*application| {
                    application.client_hs_secret.secureZero();
                    application.server_hs_secret.secureZero();
                },
            }
        }

        pub fn forgetResumptionMaster(self: *Self) void {
            switch (self.epoch) {
                .handshake => {},
                .application => |*application| {
                    application.resumption_master.secureZero();
                    application.resumption_master_valid = false;
                },
            }
        }

        pub fn ratchetClientSecret(self: *Self) void {
            ratchetSecret(Hkdf, &self.applicationMutable().client_app_secret);
        }

        pub fn ratchetServerSecret(self: *Self) void {
            ratchetSecret(Hkdf, &self.applicationMutable().server_app_secret);
        }

        pub fn ratchetClientTx(self: *Self) aead.Error!RecordLayer.Tx {
            const secret = &self.applicationMutable().client_app_secret;
            var next_secret = Hkdf.nextTrafficSecret(secret.*);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeTxRecordLayer(self.aead, next_secret);
            secret.secureZero();
            secret.* = next_secret;
            return layer;
        }

        pub fn ratchetClientRx(self: *Self) aead.Error!RecordLayer.Rx {
            const secret = &self.applicationMutable().client_app_secret;
            var next_secret = Hkdf.nextTrafficSecret(secret.*);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeRxRecordLayer(self.aead, next_secret);
            secret.secureZero();
            secret.* = next_secret;
            return layer;
        }

        pub fn ratchetServerTx(self: *Self) aead.Error!RecordLayer.Tx {
            const secret = &self.applicationMutable().server_app_secret;
            var next_secret = Hkdf.nextTrafficSecret(secret.*);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeTxRecordLayer(self.aead, next_secret);
            secret.secureZero();
            secret.* = next_secret;
            return layer;
        }

        pub fn ratchetServerRx(self: *Self) aead.Error!RecordLayer.Rx {
            const secret = &self.applicationMutable().server_app_secret;
            var next_secret = Hkdf.nextTrafficSecret(secret.*);
            defer next_secret.secureZero();
            const layer = try Hkdf.makeRxRecordLayer(self.aead, next_secret);
            secret.secureZero();
            secret.* = next_secret;
            return layer;
        }

        pub fn clientAppKey(self: *const Self) aead.Aead {
            return Hkdf.trafficKeyAead(self.aead, self.clientAppSecret().*);
        }

        pub fn serverAppKey(self: *const Self) aead.Aead {
            return Hkdf.trafficKeyAead(self.aead, self.serverAppSecret().*);
        }
    };
}

/// The two RFC 8446 §7.1 application traffic secrets and the §7.5 exporter
/// secret an established session retains. 146 bytes with the suite tag, against
/// Suite's full transcript and handshake-secret state.
pub fn AppArm(comptime Hkdf_: type) type {
    return struct {
        const Self = @This();
        pub const Hkdf = Hkdf_;

        client_app_secret: Hkdf.TrafficSecret = undefined,
        server_app_secret: Hkdf.TrafficSecret = undefined,
        exporter_master: Hkdf.Prk = undefined,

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

        pub fn exportKeyingMaterial(
            self: *const Self,
            label: []const u8,
            context: ?[]const u8,
            out: []u8,
        ) hkdf.ExportError!void {
            return Hkdf.exportKeyingMaterial(self.exporter_master, label, context, out);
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

    pub fn exportKeyingMaterial(
        self: *const AppSecrets,
        label: []const u8,
        context: ?[]const u8,
        out: []u8,
    ) hkdf.ExportError!void {
        return switch (self.*) {
            inline else => |*arm| arm.exportKeyingMaterial(label, context, out),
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
        exporter_master: Hkdf.Prk = undefined,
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

        pub fn exportKeyingMaterial(
            self: *const Self,
            label: []const u8,
            context: ?[]const u8,
            out: []u8,
        ) hkdf.ExportError!void {
            return Hkdf.exportKeyingMaterial(self.exporter_master, label, context, out);
        }
    };
}

/// The application traffic, resumption, and exporter secrets a connected
/// client retains for KeyUpdate, NewSessionTicket, and exporter derivation.
/// 196 bytes with the suite tag, against the full client Suite.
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

    /// Copy one direction's traffic secret without touching the other, so a
    /// split reader/writer pair can commit only the epoch it owns.
    pub fn copyServerSecretFrom(self: *ClientAppSecrets, other: *const ClientAppSecrets) void {
        const dst: []u8 = switch (self.*) {
            inline else => |*arm| &arm.server_app_secret.data,
        };
        const src: []const u8 = switch (other.*) {
            inline else => |*arm| &arm.server_app_secret.data,
        };
        assert(dst.len == src.len);
        @memcpy(dst, src);
    }

    pub fn copyClientSecretFrom(self: *ClientAppSecrets, other: *const ClientAppSecrets) void {
        const dst: []u8 = switch (self.*) {
            inline else => |*arm| &arm.client_app_secret.data,
        };
        const src: []const u8 = switch (other.*) {
            inline else => |*arm| &arm.client_app_secret.data,
        };
        assert(dst.len == src.len);
        @memcpy(dst, src);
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

    pub fn exportKeyingMaterial(
        self: *const ClientAppSecrets,
        label: []const u8,
        context: ?[]const u8,
        out: []u8,
    ) hkdf.ExportError!void {
        return switch (self.*) {
            inline else => |*arm| arm.exportKeyingMaterial(label, context, out),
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

    pub fn exportKeyingMaterial(
        self: *const Suite,
        label: []const u8,
        context: ?[]const u8,
        out: []u8,
    ) hkdf.ExportError!void {
        return switch (self.*) {
            .buffering => error.NotConnected,
            inline .sha256, .sha384 => |*arm| arm.exportKeyingMaterial(label, context, out),
        };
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

    inline fn applicationSecretBytes(
        arm: anytype,
        comptime field: []const u8,
    ) []const u8 {
        return @field(arm.applicationEpoch(), field).data[0..@TypeOf(arm.*).Hkdf.prk_len];
    }

    /// Copy one direction's application traffic secret without touching the
    /// other direction or any handshake-epoch material. Split client halves
    /// use this to commit only RX- or TX-owned state.
    pub fn copyServerAppSecretFrom(self: *Suite, other: *const Suite) void {
        const dst: []u8 = switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*arm| switch (arm.epoch) {
                .application => |*app| app.server_app_secret.data[0..@TypeOf(arm.*).Hkdf.prk_len],
                .handshake => unreachable,
            },
        };
        const src: []const u8 = switch (other.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*arm| applicationSecretBytes(arm, "server_app_secret"),
        };
        assert(dst.len == src.len);
        @memcpy(dst, src);
    }

    pub fn copyClientAppSecretFrom(self: *Suite, other: *const Suite) void {
        const dst: []u8 = switch (self.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*arm| switch (arm.epoch) {
                .application => |*app| app.client_app_secret.data[0..@TypeOf(arm.*).Hkdf.prk_len],
                .handshake => unreachable,
            },
        };
        const src: []const u8 = switch (other.*) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*arm| applicationSecretBytes(arm, "client_app_secret"),
        };
        assert(dst.len == src.len);
        @memcpy(dst, src);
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
                const app = arm.applicationEpoch();
                const secrets: ClientAppArm(hkdf.HkdfSha256) = .{
                    .client_app_secret = app.client_app_secret,
                    .server_app_secret = app.server_app_secret,
                    .resumption_master = app.resumption_master,
                    .exporter_master = app.exporter_master,
                    .resumption_master_valid = app.resumption_master_valid,
                };
                break :blk switch (arm.aead) {
                    .aes_128_gcm_sha256 => .{ .aes_128_gcm_sha256 = secrets },
                    .chacha20_poly1305_sha256 => .{ .chacha20_poly1305_sha256 = secrets },
                    .aes_256_gcm_sha384 => unreachable,
                };
            },
            inline .sha384 => |*arm| blk: {
                const app = arm.applicationEpoch();
                break :blk .{ .aes_256_gcm_sha384 = .{
                    .client_app_secret = app.client_app_secret,
                    .server_app_secret = app.server_app_secret,
                    .resumption_master = app.resumption_master,
                    .exporter_master = app.exporter_master,
                    .resumption_master_valid = app.resumption_master_valid,
                } };
            },
        };
    }

    /// Copy only the two application traffic secrets and the suite tag into
    /// the compact post-extraction state.
    pub fn appSecrets(self: *const Suite) AppSecrets {
        return switch (self.*) {
            .buffering => unreachable,
            inline .sha256 => |*arm| blk: {
                const app = arm.applicationEpoch();
                const app_arm: AppArm(hkdf.HkdfSha256) = .{
                    .client_app_secret = app.client_app_secret,
                    .server_app_secret = app.server_app_secret,
                    .exporter_master = app.exporter_master,
                };
                break :blk switch (arm.aead) {
                    .aes_128_gcm_sha256 => .{ .aes_128_gcm_sha256 = app_arm },
                    .chacha20_poly1305_sha256 => .{ .chacha20_poly1305_sha256 = app_arm },
                    .aes_256_gcm_sha384 => unreachable,
                };
            },
            inline .sha384 => |*arm| blk: {
                const app = arm.applicationEpoch();
                break :blk .{ .aes_256_gcm_sha384 = .{
                    .client_app_secret = app.client_app_secret,
                    .server_app_secret = app.server_app_secret,
                    .exporter_master = app.exporter_master,
                } };
            },
        };
    }
};

// RFC 8446 §7.1 — erase obsolete handshake secrets. Closing the handshake
// epoch wipes the handshake secret and finished keys; the application epoch
// keeps the live application secrets and wipes the retained handshake traffic
// secrets only when `forgetHandshakeSecrets` runs.
test "secret lifecycle preserves live epochs and clears owned secret fields" {
    const testing = std.testing;
    inline for (.{
        .{ hkdf.HkdfSha256, Sha256, CipherSuite.aes_128_gcm_sha256 },
        .{ hkdf.HkdfSha384, Sha384, CipherSuite.aes_256_gcm_sha384 },
    }) |parameters| {
        var arm: HashArm(parameters[0], parameters[1]) = .{
            .transcript = .init(.{}),
            .aead = parameters[2],
            .epoch = .{ .handshake = .{
                .handshake_secret = .init(@splat(0xa5)),
                .client_hs_secret = .init(@splat(0xa5)),
                .server_hs_secret = .init(@splat(0xa5)),
                .client_finished_key = .init(@splat(0xa5)),
                .server_finished_key = .init(@splat(0xa5)),
            } },
        };
        const transcript = arm.transcript.peek();
        arm.forgetHandshakeSecrets();
        switch (arm.epoch) {
            .handshake => |*h| {
                inline for (.{
                    "handshake_secret",
                    "client_hs_secret",
                    "server_hs_secret",
                    "client_finished_key",
                    "server_finished_key",
                }) |field| try testing.expect(mem.allEqual(u8, &@field(h, field).data, 0));
            },
            .application => unreachable,
        }
        try testing.expectEqual(parameters[2], arm.aead);
        try testing.expectEqualSlices(u8, &transcript, &arm.transcript.peek());

        // The application epoch carries the application secrets and the
        // retained handshake traffic secrets until they are erased.
        arm.epoch = .{ .application = .{
            .client_app_secret = .init(@splat(0xa5)),
            .server_app_secret = .init(@splat(0xa5)),
            .resumption_master = .init(@splat(0xa5)),
            .resumption_master_valid = true,
            .exporter_master = .init(@splat(0xa5)),
            .client_hs_secret = .init(@splat(0xa5)),
            .server_hs_secret = .init(@splat(0xa5)),
        } };
        arm.forgetHandshakeSecrets();
        const app = arm.applicationEpoch();
        inline for (.{ "client_hs_secret", "server_hs_secret" }) |field|
            try testing.expect(mem.allEqual(u8, &@field(app, field).data, 0));
        inline for (.{
            "client_app_secret",
            "server_app_secret",
            "resumption_master",
            "exporter_master",
        }) |field|
            try testing.expect(mem.allEqual(u8, &@field(app, field).data, 0xa5));
        try testing.expect(arm.resumptionMasterValid());
        try testing.expectEqual(parameters[2], arm.aead);
        try testing.expectEqualSlices(u8, &transcript, &arm.transcript.peek());
        arm.forgetResumptionMaster();
        try testing.expect(mem.allEqual(u8, &arm.resumptionMasterPrk().data, 0));
        try testing.expect(!arm.resumptionMasterValid());
        try testing.expect(mem.allEqual(u8, &app.client_app_secret.data, 0xa5));
        try testing.expect(mem.allEqual(u8, &app.server_app_secret.data, 0xa5));
        arm.secureZero();
        const raw: *const [@sizeOf(@TypeOf(arm))]u8 = @ptrCast(&arm);
        try testing.expect(mem.allEqual(u8, raw, 0));
    }
}

// RFC 8446 §7.1, §7.2 — extraction copies only the two application traffic
// secrets, and a KeyUpdate ratchet advances only the selected epoch.
test "AppSecrets: compact copy of application traffic secrets ratchets independently" {
    const testing = std.testing;
    const suite: Suite = .{ .sha256 = .{
        .transcript = .init(.{}),
        .aead = .aes_128_gcm_sha256,
        .epoch = .{ .application = .{
            .client_app_secret = .init(@splat(0x66)),
            .server_app_secret = .init(@splat(0x77)),
            .resumption_master_valid = true,
            .exporter_master = .init(@splat(0x88)),
        } },
    } };
    try testing.expectEqual(@as(usize, 146), @sizeOf(AppSecrets));
    var app = suite.appSecrets();
    defer app.secureZero();
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, app.suite());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x66)), app.clientSecretBytes());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x77)), app.serverSecretBytes());
    var full_export: [32]u8 = undefined;
    var compact_export: [32]u8 = undefined;
    try suite.sha256.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &full_export);
    try app.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &compact_export);
    try testing.expectEqualSlices(u8, &full_export, &compact_export);

    var rx = try app.ratchetClientRx();
    defer rx.deinit();
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x77)), app.serverSecretBytes());
    try testing.expect(!mem.eql(u8, app.clientSecretBytes(), &@as([32]u8, @splat(0x66))));
    // The full suite keeps the pre-extraction secret; AppSecrets owns a copy.
    try testing.expectEqualSlices(
        u8,
        &@as([32]u8, @splat(0x66)),
        &suite.sha256.applicationEpoch().client_app_secret.data,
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
        .epoch = .{ .application = .{
            .client_app_secret = .init(@splat(0x66)),
            .server_app_secret = .init(@splat(0x77)),
            .resumption_master = .init(@splat(0x88)),
            .resumption_master_valid = true,
            .exporter_master = .init(@splat(0x99)),
        } },
    };
    const suite: Suite = .{ .sha256 = arm };
    try testing.expectEqual(@as(usize, 196), @sizeOf(ClientAppSecrets));
    var app = suite.clientAppSecrets();
    defer app.secureZero();
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, app.suite());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x66)), app.clientSecretBytes());
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0x77)), app.serverSecretBytes());
    var full_export: [32]u8 = undefined;
    var compact_export: [32]u8 = undefined;
    try suite.sha256.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &full_export);
    try app.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &compact_export);
    try testing.expectEqualSlices(u8, &full_export, &compact_export);

    // A ticket PSK matches HKDF-Expand-Label over the retained resumption
    // master secret.
    var expected_psk: [48]u8 = undefined;
    defer crypto.secureZero(u8, &expected_psk);
    {
        var key: hkdf.HkdfSha256.Keyed = .init(&arm.resumptionMasterPrk().data);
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
    // SHA-256 derives only prk_len bytes; the buffer tail is untouched.
    try testing.expectEqualSlices(
        u8,
        expected_psk[0..hkdf.HkdfSha256.prk_len],
        from_app[0..hkdf.HkdfSha256.prk_len],
    );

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
