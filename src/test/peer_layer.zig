//! Test-only helpers that mirror a live traffic epoch as a standalone
//! bidirectional `RecordLayer`, so scenario and fuzz tests can craft or
//! inspect peer records without the engine exposing raw traffic keys.

const aead = @import("../aead.zig");
const Iv = aead.Iv;
const CipherSuite = @import("../cipher_suite.zig").CipherSuite;
const ClientHandshake = @import("../ClientHandshake.zig");
const EstablishedClientSession = @import("../EstablishedClientSession.zig");
const EstablishedSession = @import("../EstablishedSession.zig");
const hkdf = @import("../hkdf.zig");
const RecordLayer = @import("../RecordLayer.zig");
const ServerHandshake = @import("../ServerHandshake.zig");

fn mirrorLayer(
    suite: CipherSuite,
    bytes: []const u8,
    iv: Iv,
    seq: u64,
    inner_limit: u16,
) aead.Error!RecordLayer {
    return switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => blk: {
            const H = hkdf.HkdfSha256;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRecordLayer(suite, secret);
            layer.iv = iv;
            layer.seq = seq;
            layer.inner_limit = inner_limit;
            break :blk layer;
        },
        .aes_256_gcm_sha384 => blk: {
            const H = hkdf.HkdfSha384;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRecordLayer(suite, secret);
            layer.iv = iv;
            layer.seq = seq;
            layer.inner_limit = inner_limit;
            break :blk layer;
        },
    };
}

/// Standalone layer keyed like the client engine's current RX epoch.
pub fn fromClientRx(self: *const ClientHandshake) aead.Error!RecordLayer {
    const suite = self.core.selectedSuite().?;
    const secrets = if (self.isConnected())
        self.core.applicationSecrets().?
    else
        self.core.handshakeSecrets().?;
    return mirrorLayer(
        suite,
        secrets.server[0..secrets.len],
        self.rx.iv,
        self.rx.seq,
        self.rx.inner_limit,
    );
}

/// Standalone layer keyed like the client engine's current TX epoch.
pub fn fromClientTx(self: *const ClientHandshake) aead.Error!RecordLayer {
    const suite = self.core.selectedSuite().?;
    const secrets = if (self.isConnected())
        self.core.applicationSecrets().?
    else
        self.core.handshakeSecrets().?;
    return mirrorLayer(
        suite,
        secrets.client[0..secrets.len],
        self.tx.iv,
        self.tx.seq,
        self.tx.inner_limit,
    );
}

/// Standalone layer keyed like the server engine's current RX epoch.
pub fn fromServerRx(self: *const ServerHandshake) aead.Error!RecordLayer {
    const suite = self.core.selectedSuite().?;
    const secrets = if (self.core.isConnected())
        self.core.applicationSecrets().?
    else
        self.core.handshakeSecrets().?;
    return mirrorLayer(
        suite,
        secrets.client[0..secrets.len],
        self.rx.iv,
        self.rx.seq,
        self.rx.inner_limit,
    );
}

/// Standalone layer keyed like the server engine's current TX epoch.
pub fn fromServerTx(self: *const ServerHandshake) aead.Error!RecordLayer {
    const suite = self.core.selectedSuite().?;
    const secrets = if (self.core.state() == .wait_flight)
        self.core.handshakeSecrets().?
    else
        self.core.applicationSecrets().?;
    return mirrorLayer(
        suite,
        secrets.server[0..secrets.len],
        self.tx.iv,
        self.tx.seq,
        self.tx.inner_limit,
    );
}

/// Standalone layer keyed like the server engine's early-data RX epoch.
pub fn fromServerEarlyRx(self: *const ServerHandshake) aead.Error!RecordLayer {
    const early = self.early_rx orelse unreachable;
    return mirrorLayer(
        self.core.selectedSuite().?,
        self.core.earlySecret().?,
        early.iv,
        early.seq,
        early.inner_limit,
    );
}

/// Standalone layer keyed like an established session's RX epoch.
pub fn fromSessionRx(session: *const EstablishedSession) aead.Error!RecordLayer {
    return mirrorLayer(
        session.suite.suite(),
        session.suite.clientSecretBytes(),
        session.rx.iv,
        session.rx.seq,
        session.rx.inner_limit,
    );
}

/// Standalone layer keyed like an established server session's TX epoch.
pub fn fromSessionTx(session: *const EstablishedSession) aead.Error!RecordLayer {
    return mirrorLayer(
        session.suite.suite(),
        session.suite.serverSecretBytes(),
        session.tx.iv,
        session.tx.seq,
        session.tx.inner_limit,
    );
}

/// Standalone layer keyed like an established client session's RX epoch
/// (the peer server's TX key).
pub fn fromClientSessionRx(session: *const EstablishedClientSession) aead.Error!RecordLayer {
    return mirrorLayer(
        session.suite.suite(),
        session.suite.serverSecretBytes(),
        session.rx.iv,
        session.rx.seq,
        session.rx.inner_limit,
    );
}

/// Standalone layer keyed like an established client session's TX epoch
/// (this client's TX key).
pub fn fromClientSessionTx(session: *const EstablishedClientSession) aead.Error!RecordLayer {
    return mirrorLayer(
        session.suite.suite(),
        session.suite.clientSecretBytes(),
        session.tx.iv,
        session.tx.seq,
        session.tx.inner_limit,
    );
}
