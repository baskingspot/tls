//! Optional retention of TLS 1.3 traffic secrets.
//!
//! The engine derives these secrets during the handshake and normally wipes
//! them as soon as the record layers exist. A caller that needs the secrets
//! themselves - a QUIC implementation deriving its own packet keys, or a
//! diagnostic - asks for them at construction and lends storage.
//!
//! Retention is opt-in because it lengthens the window in which keying
//! material sits in memory. Without `Config.traffic_secrets`, the engine
//! behaves exactly as before: derive, build the layers, wipe.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const fmt = std.fmt;
const testing = std.testing;

/// Longest traffic secret: a SHA-384 output.
pub const max_len = 48;

/// Longest NSS Key Log line (`SERVER_HANDSHAKE_TRAFFIC_SECRET` (31) + space +
/// 64 hex client_random + space + 96 hex SHA-384 secret + newline = 194 bytes).
pub const max_keylog_line_len: usize = 31 + 1 + 64 + 1 + (max_len * 2) + 1;

/// NSS Key Log labels for TLS 1.3 and QUIC traffic secrets (Wireshark format).
pub const KeyLogLabel = enum {
    client_early_traffic_secret,
    client_handshake_traffic_secret,
    server_handshake_traffic_secret,
    client_traffic_secret_0,
    server_traffic_secret_0,

    pub fn name(self: KeyLogLabel) []const u8 {
        return switch (self) {
            .client_early_traffic_secret => "CLIENT_EARLY_TRAFFIC_SECRET",
            .client_handshake_traffic_secret => "CLIENT_HANDSHAKE_TRAFFIC_SECRET",
            .server_handshake_traffic_secret => "SERVER_HANDSHAKE_TRAFFIC_SECRET",
            .client_traffic_secret_0 => "CLIENT_TRAFFIC_SECRET_0",
            .server_traffic_secret_0 => "SERVER_TRAFFIC_SECRET_0",
        };
    }
};

/// Pure-bytes callback for exporting TLS 1.3 / QUIC traffic secrets in NSS
/// `SSLKEYLOGFILE` format without coupling the TLS engine to filesystem I/O.
pub const KeyLog = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, line: []const u8) void,

    /// Format one NSS key-log line into a scrubbed stack buffer and hand it to
    /// the callback.
    pub fn logLine(
        self: KeyLog,
        label: KeyLogLabel,
        client_random: *const [32]u8,
        secret: []const u8,
    ) void {
        var buf: [max_keylog_line_len]u8 = undefined;
        defer crypto.secureZero(u8, &buf);
        const line = formatKeyLogLine(&buf, label, client_random, secret) catch unreachable;
        self.write(self.context, line);
    }
};

/// Format one NSS Key Log line (`<LABEL> <client_random_hex> <secret_hex>\n`)
/// into caller-owned `out`. Returns `error.NoSpace` if `out` is too small.
pub fn formatKeyLogLine(
    out: []u8,
    label: KeyLogLabel,
    client_random: *const [32]u8,
    secret: []const u8,
) error{NoSpace}![]u8 {
    assert(secret.len <= max_len);
    const label_bytes = label.name();
    const total = label_bytes.len + 1 + 64 + 1 + (secret.len * 2) + 1;
    if (out.len < total) return error.NoSpace;

    var pos: usize = 0;
    @memcpy(out[pos..][0..label_bytes.len], label_bytes);
    pos += label_bytes.len;
    out[pos] = ' ';
    pos += 1;

    const hex_cr = fmt.bytesToHex(client_random.*, .lower);
    @memcpy(out[pos..][0..64], &hex_cr);
    pos += 64;
    out[pos] = ' ';
    pos += 1;

    for (secret) |byte| {
        const pair = fmt.bytesToHex([1]u8{byte}, .lower);
        out[pos] = pair[0];
        out[pos + 1] = pair[1];
        pos += 2;
    }
    out[pos] = '\n';
    pos += 1;
    assert(pos == total);
    return out[0..pos];
}

/// One traffic secret. `len` is the negotiated hash length, 32 for SHA-256
/// suites and 48 for SHA-384.
pub const Secret = struct {
    data: [max_len]u8,
    len: u8,

    pub fn init(raw: []const u8) Secret {
        assert(raw.len <= max_len);
        var secret: Secret = .{ .data = undefined, .len = @intCast(raw.len) };
        @memcpy(secret.data[0..raw.len], raw);
        return secret;
    }

    pub fn bytes(self: *const Secret) []const u8 {
        return self.data[0..self.len];
    }

    pub fn secureZero(self: *Secret) void {
        crypto.secureZero(u8, self.data[0..self.len]);
    }
};

/// The secrets a caller asked to keep. Each is null until the handshake
/// derives it, so a caller can tell "not yet" from "not retained".
pub const TrafficSecrets = struct {
    /// RFC 8446 §7.1 - "c hs traffic", "s hs traffic".
    client_handshake: ?Secret,
    server_handshake: ?Secret,
    /// RFC 8446 §7.1 - "c ap traffic", "s ap traffic".
    client_application: ?Secret,
    server_application: ?Secret,
    /// RFC 8446 §7.1 - "c e traffic". Only with 0-RTT.
    client_early: ?Secret,
    /// Negotiated hash length: 32 or 48. Zero before negotiation.
    len: u8,

    pub fn init() TrafficSecrets {
        return .{
            .client_handshake = null,
            .server_handshake = null,
            .client_application = null,
            .server_application = null,
            .client_early = null,
            .len = 0,
        };
    }

    /// Wipe every held secret. The caller owns this storage and owns clearing
    /// it; the engine never writes lent memory on teardown.
    pub fn secureZero(self: *TrafficSecrets) void {
        inline for (.{
            "client_handshake",
            "server_handshake",
            "client_application",
            "server_application",
            "client_early",
        }) |field| {
            if (@field(self, field)) |*value| value.secureZero();
        }
        self.* = .init();
    }

    pub fn setHandshake(self: *TrafficSecrets, client: []const u8, server: []const u8) void {
        self.client_handshake = .init(client);
        self.server_handshake = .init(server);
        self.len = @intCast(client.len);
    }

    pub fn setClientApplication(self: *TrafficSecrets, bytes: []const u8) void {
        self.client_application = .init(bytes);
        self.len = @intCast(bytes.len);
    }

    pub fn setServerApplication(self: *TrafficSecrets, bytes: []const u8) void {
        self.server_application = .init(bytes);
        self.len = @intCast(bytes.len);
    }

    pub fn setClientEarly(self: *TrafficSecrets, bytes: []const u8) void {
        self.client_early = .init(bytes);
        self.len = @intCast(bytes.len);
    }

    /// RFC 8446 §7.1 HKDF-Expand-Label over a held secret, with an empty
    /// context. RFC 9001 §5.1 uses exactly this form with the labels
    /// "quic key", "quic iv", and "quic hp" - those labels belong to the
    /// QUIC implementation, not here.
    pub fn expand(
        comptime Hkdf: type,
        secret: *const Secret,
        comptime label: []const u8,
        out: []u8,
    ) void {
        assert(secret.len == Hkdf.prk_len);
        var prk: Hkdf.Prk = undefined;
        @memcpy(prk.data[0..secret.len], secret.data[0..secret.len]);
        defer crypto.secureZero(u8, &prk.data);
        Hkdf.expandLabel(out, label, "", prk);
    }
};

test "a set secret is readable, sized, and zeroed" {
    var secrets: TrafficSecrets = .init();
    try testing.expectEqual(@as(?Secret, null), secrets.client_handshake);
    try testing.expectEqual(@as(u8, 0), secrets.len);

    secrets.setHandshake(&@as([32]u8, @splat(0xa5)), &@as([32]u8, @splat(0x5a)));
    try testing.expectEqual(@as(u8, 32), secrets.len);
    try testing.expectEqual(@as(usize, 32), secrets.client_handshake.?.bytes().len);
    try testing.expectEqual(@as(u8, 0xa5), secrets.client_handshake.?.bytes()[0]);
    try testing.expectEqual(@as(u8, 0x5a), secrets.server_handshake.?.bytes()[0]);

    secrets.secureZero();
    try testing.expectEqual(@as(?Secret, null), secrets.client_handshake);
    try testing.expectEqual(@as(?Secret, null), secrets.server_handshake);
}

test "sha384 secrets carry 48 bytes" {
    var secrets: TrafficSecrets = .init();
    secrets.setClientApplication(&@as([48]u8, @splat(0x11)));
    try testing.expectEqual(@as(u8, 48), secrets.len);
    try testing.expectEqual(@as(usize, 48), secrets.client_application.?.bytes().len);
    secrets.secureZero();
}

test "secureZero wipes the bytes, not just the optionals" {
    var secret: Secret = .init(&@as([32]u8, @splat(0xff)));
    const held: *const [max_len]u8 = &secret.data;
    secret.secureZero();
    for (held.*[0..32]) |byte| try testing.expectEqual(@as(u8, 0), byte);
}

test "expand derives a QUIC-shaped label from a held secret" {
    // RFC 8448 §3 traffic secrets are SHA-256; the expected bytes here are a
    // self-consistency check, not a published vector: same input, same output.
    const hkdf = @import("hkdf.zig");
    var secrets: TrafficSecrets = .init();
    secrets.setClientApplication(&@as([32]u8, @splat(0x42)));
    var first: [16]u8 = undefined;
    var second: [16]u8 = undefined;
    TrafficSecrets.expand(hkdf.HkdfSha256, &secrets.client_application.?, "quic key", &first);
    TrafficSecrets.expand(hkdf.HkdfSha256, &secrets.client_application.?, "quic key", &second);
    try testing.expectEqualSlices(u8, &first, &second);
    var other: [16]u8 = undefined;
    TrafficSecrets.expand(hkdf.HkdfSha256, &secrets.client_application.?, "quic iv", &other);
    try testing.expect(!std.mem.eql(u8, &first, &other));
    secrets.secureZero();
}

test "formatKeyLogLine emits valid NSS key-log lines for SHA-256 and SHA-384 secrets" {
    const client_random: [32]u8 = @splat(0xab);
    const secret32: [32]u8 = @splat(0x0f);
    var buf: [max_keylog_line_len]u8 = undefined;

    const line = try formatKeyLogLine(
        &buf,
        .client_handshake_traffic_secret,
        &client_random,
        &secret32,
    );
    const expected = "CLIENT_HANDSHAKE_TRAFFIC_SECRET " ++
        "abababababababababababababababababababababababababababababababab " ++
        "0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f\n";
    try testing.expectEqualStrings(expected, line);

    const secret48: [48]u8 = @splat(0x5c);
    const line48 = try formatKeyLogLine(
        &buf,
        .server_handshake_traffic_secret,
        &client_random,
        &secret48,
    );
    try testing.expectEqual(max_keylog_line_len, line48.len);
    try testing.expectStringStartsWith(line48, "SERVER_HANDSHAKE_TRAFFIC_SECRET ");
    try testing.expectEqual(@as(u8, '\n'), line48[line48.len - 1]);

    var tiny: [32]u8 = undefined;
    try testing.expectError(
        error.NoSpace,
        formatKeyLogLine(&tiny, .client_traffic_secret_0, &client_random, &secret32),
    );
}

test "KeyLog.logLine invokes callback with formatted line" {
    const Capture = struct {
        const Self = @This();
        buf: [max_keylog_line_len]u8 = undefined,
        len: usize = 0,

        fn onWrite(ctx: *anyopaque, line: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            @memcpy(self.buf[0..line.len], line);
            self.len = line.len;
        }
    };
    var cap: Capture = .{};
    const key_log: KeyLog = .{ .context = &cap, .write = Capture.onWrite };
    const cr: [32]u8 = @splat(0x12);
    const sec: [32]u8 = @splat(0x34);
    key_log.logLine(.server_traffic_secret_0, &cr, &sec);
    try testing.expectEqualStrings(
        "SERVER_TRAFFIC_SECRET_0 " ++
            "1212121212121212121212121212121212121212121212121212121212121212 " ++
            "3434343434343434343434343434343434343434343434343434343434343434\n",
        cap.buf[0..cap.len],
    );
}
