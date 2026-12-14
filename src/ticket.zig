//! Allocation-free stateless TLS 1.3 session ticket sealing, opening, and key
//! rotation (RFC 8446 §4.6.1).
//!
//! Tickets are sealed with `std.crypto.aead.aes_gcm.Aes256Gcm` rather than the
//! active libcrypto backend. That is an explicit exception to the libcrypto-only
//! production backend rule (like `hkdf.zig` and `ecdsa.zig`): raw key bytes are
//! immutable and carry no per-context heap state, so one `*const KeyRing` can be
//! shared read-only across worker threads without locking or `deinit`. Ticket
//! encryption therefore sits outside any linked FIPS provider boundary.
//!
//! SNI (ASCII case-folded) and ALPN are authenticated in AAD rather than stored
//! in the ticket, keeping the sealed identity fixed at 92 bytes (SHA-256 suites)
//! or 108 bytes (SHA-384 suites), well within the 256-byte server issuance cap.
//! Opened tickets always set `max_early_data_size = null`; 0-RTT requires a
//! separate caller-owned anti-replay store.

const std = @import("std");
const ascii = std.ascii;
const crypto = std.crypto;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const stdx = @import("stdx");
const buffer = stdx.buffer;

const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const NewSessionTicket = @import("NewSessionTicket.zig");
const ServerHandshake = @import("ServerHandshake.zig");
const wire = @import("wire.zig");

/// AES-256-GCM over Zig's std primitives with the software-AES bitsliced batch
/// zero-padded (matches `baskingspot/crypto`'s `aes_gcm_native.zig`).
/// `std.crypto.core.aes.soft.bitslicedOperation` reads an entire parallel batch
/// even for one-block encrypts, leaving unused lanes undefined under Memcheck.
const Aes256Gcm = struct {
    const Base = crypto.core.aes;
    const Ghash = crypto.onetimeauth.Ghash;
    const modes = crypto.core.modes;
    const Aes = struct {
        pub const key_bits = Base.Aes256.key_bits;
        pub const block = Base.Aes256.block;
        pub const block_length = Base.Aes256.block.block_length;

        inner: Base.AesEncryptCtx(Base.Aes256),

        fn initEnc(key: [key_bits / 8]u8) Aes {
            return .{ .inner = Base.Aes256.initEnc(key) };
        }

        pub fn encrypt(self: Aes, out: *[block_length]u8, input: *const [block_length]u8) void {
            if (Base.has_hardware_support) return self.inner.encrypt(out, input);
            const count = block.parallel.optimal_parallel_blocks;
            var source: [count * block_length]u8 = @splat(0);
            source[0..block_length].* = input.*;
            var encrypted: [count * block_length]u8 = undefined;
            self.inner.encryptWide(count, &encrypted, &source);
            out.* = encrypted[0..block_length].*;
        }

        pub fn encryptWide(
            self: Aes,
            comptime count: usize,
            out: *[count * block_length]u8,
            input: *const [count * block_length]u8,
        ) void {
            self.inner.encryptWide(count, out, input);
        }

        pub fn xorWide(
            self: Aes,
            comptime count: usize,
            out: *[count * block_length]u8,
            input: *const [count * block_length]u8,
            counters: [count * block_length]u8,
        ) void {
            self.inner.xorWide(count, out, input, counters);
        }
    };

    pub const tag_length = 16;
    pub const nonce_length = 12;
    pub const key_length = 32;

    fn encrypt(
        ciphertext: []u8,
        tag: *[tag_length]u8,
        plaintext: []const u8,
        ad: []const u8,
        npub: [nonce_length]u8,
        key: [key_length]u8,
    ) void {
        assert(ciphertext.len == plaintext.len);
        const aes = Aes.initEnc(key);
        var h: [16]u8 = undefined;
        aes.encrypt(&h, &@splat(0));

        var t: [16]u8 = undefined;
        var j: [16]u8 = undefined;
        j[0..nonce_length].* = npub;
        mem.writeInt(u32, j[nonce_length..][0..4], 1, .big);
        aes.encrypt(&t, &j);

        const block_count = @divCeil(ad.len, Ghash.block_length) +
            @divCeil(ciphertext.len, Ghash.block_length) + 1;
        var mac = Ghash.initForBlockCount(&h, block_count);
        mac.update(ad);
        mac.pad();

        mem.writeInt(u32, j[nonce_length..][0..4], 2, .big);
        modes.ctr(Aes, aes, ciphertext, plaintext, j, .big);
        mac.update(ciphertext);
        mac.pad();

        var final_block = h;
        mem.writeInt(u64, final_block[0..8], @as(u64, ad.len) * 8, .big);
        mem.writeInt(u64, final_block[8..16], @as(u64, plaintext.len) * 8, .big);
        mac.update(&final_block);
        mac.final(tag);
        for (t, 0..) |x, i| tag[i] ^= x;
    }

    fn decrypt(
        plaintext: []u8,
        ciphertext: []const u8,
        tag: [tag_length]u8,
        ad: []const u8,
        npub: [nonce_length]u8,
        key: [key_length]u8,
    ) crypto.errors.AuthenticationError!void {
        assert(plaintext.len == ciphertext.len);
        const aes = Aes.initEnc(key);
        var h: [16]u8 = undefined;
        aes.encrypt(&h, &@splat(0));

        var t: [16]u8 = undefined;
        var j: [16]u8 = undefined;
        j[0..nonce_length].* = npub;
        mem.writeInt(u32, j[nonce_length..][0..4], 1, .big);
        aes.encrypt(&t, &j);

        const block_count = @divCeil(ad.len, Ghash.block_length) +
            @divCeil(ciphertext.len, Ghash.block_length) + 1;
        var mac = Ghash.initForBlockCount(&h, block_count);
        mac.update(ad);
        mac.pad();
        mac.update(ciphertext);
        mac.pad();

        var final_block = h;
        mem.writeInt(u64, final_block[0..8], @as(u64, ad.len) * 8, .big);
        mem.writeInt(u64, final_block[8..16], @as(u64, ciphertext.len) * 8, .big);
        mac.update(&final_block);
        var computed_tag: [Ghash.mac_length]u8 = undefined;
        mac.final(&computed_tag);
        for (t, 0..) |x, i| computed_tag[i] ^= x;

        const valid = crypto.timing_safe.eql([tag_length]u8, computed_tag, tag);
        if (!valid) {
            crypto.secureZero(u8, &computed_tag);
            crypto.secureZero(u8, plaintext);
            return error.AuthenticationFailed;
        }

        mem.writeInt(u32, j[nonce_length..][0..4], 2, .big);
        modes.ctr(Aes, aes, plaintext, ciphertext, j, .big);
    }
};

pub const version: u8 = 1;
pub const key_id_len = 4;
pub const secret_len = Aes256Gcm.key_length;
pub const nonce_len = Aes256Gcm.nonce_length;
pub const tag_len = Aes256Gcm.tag_length;
pub const header_len = 1 + key_id_len + nonce_len;
const plaintext_fixed_len = 2 + 8 + 8 + 4 + 4 + 1;
pub const sealed_len_sha256 = header_len + plaintext_fixed_len + 32 + tag_len;
pub const sealed_len_sha384 = header_len + plaintext_fixed_len + 48 + tag_len;
pub const max_sealed_len = sealed_len_sha384;
pub const max_keys = 4;

const aad_domain = "baskingspot-tls-ticket-v1";
const max_name_len = 255;
const max_aad_len = aad_domain.len + header_len + (1 + 2 + max_name_len) * 2;

comptime {
    assert(secret_len == 32);
    assert(nonce_len == 12);
    assert(tag_len == 16);
    assert(sealed_len_sha256 == 92);
    assert(sealed_len_sha384 == 108);
    assert(max_sealed_len <= ServerHandshake.max_ticket_identity_len);
}

/// One ticket-encryption key (STEK) identified by a random 4-byte key ID.
pub const Key = struct {
    id: [key_id_len]u8,
    secret: [secret_len]u8,

    pub fn secureZero(self: *Key) void {
        crypto.secureZero(u8, mem.asBytes(self));
    }
};

pub const SealError = error{
    BufferTooShort,
    EmptyKeyRing,
    InvalidPskLength,
    TicketLifetimeTooLong,
    ZeroTicketLifetime,
    AuthLifetimeExpired,
    ServerNameTooLong,
    AlpnTooLong,
};

// ast-grep-ignore: public-struct-field-default -- options bag for AAD and deadline
pub const SealParams = struct {
    psk: *const ServerHandshake.TicketPsk,
    /// Fresh 96-bit random nonce per issued ticket.
    nonce: [nonce_len]u8,
    /// Fresh 32-bit random obfuscation value mirrored in NewSessionTicket.
    ticket_age_add: u32,
    /// Current wall/epoch time in milliseconds.
    issued_at_ms: i64,
    /// Requested ticket lifetime in seconds (1..=604800).
    lifetime_sec: u32,
    /// Optional total authentication deadline (ms). When re-issuing on a
    /// resumed connection, pass the opened ticket's `auth_not_after_ms` so
    /// re-issuance cannot extend original authentication forever (RFC 8446 §4.6.1).
    /// Null defaults to `issued_at_ms + lifetime_sec * 1000`.
    auth_not_after_ms: ?i64 = null,
    /// SNI authenticated on this connection (bound in AAD, ASCII case-folded).
    server_name: ?[]const u8 = null,
    /// ALPN selected on this connection (bound in AAD, exact bytes).
    alpn: ?[]const u8 = null,
};

pub const SealedTicket = struct {
    /// Sealed opaque ticket identity slice backed by caller's `out` buffer.
    identity: []const u8,
    /// Effective lifetime in seconds (clamped to remaining `auth_not_after_ms`).
    lifetime_sec: u32,
    /// Authentication deadline sealed inside the ticket.
    auth_not_after_ms: i64,
};

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one policy knob
pub const OpenPolicy = struct {
    /// Current wall/epoch time in milliseconds.
    now_ms: i64,
    /// Allowed clock skew for `issued_at_ms` in the future (e.g. fleet keys).
    max_future_skew_ms: u32 = 60_000,
    /// Optional server-side maximum ticket age in ms, tighter than the ticket's
    /// sealed `lifetime_sec`.
    max_age_ms: ?u64 = null,
    /// Optional tolerance (ms) between server elapsed age and the client's
    /// de-obfuscated `obfuscated_ticket_age -% ticket_age_add`. Null disables
    /// client-age window rejection (RFC 8446 §4.2.10 only mandates it for 0-RTT).
    age_window_ms: ?u32 = null,
};

pub const OpenedTicket = struct {
    entry: ServerHandshake.PskEntry,
    issued_at_ms: i64,
    auth_not_after_ms: i64,
    ticket_age_add: u32,
    lifetime_sec: u32,

    pub const empty: OpenedTicket = .{
        .entry = .empty,
        .issued_at_ms = 0,
        .auth_not_after_ms = 0,
        .ticket_age_add = 0,
        .lifetime_sec = 0,
    };

    pub fn secureZero(self: *OpenedTicket) void {
        crypto.secureZero(u8, mem.asBytes(self));
    }
};

/// Fixed-capacity rotating ticket key ring. Key 0 seals new tickets; every
/// key in the ring can open tickets matching its `id`.
pub const KeyRing = struct {
    keys: buffer.Array(Key, max_keys),

    pub const empty: KeyRing = .{ .keys = .empty };

    pub fn init(initial: Key) KeyRing {
        var ring: KeyRing = .empty;
        ring.keys.appendAssumeCapacity(initial);
        return ring;
    }

    /// Install `next_key` as the active sealing key (index 0) and retain older
    /// keys for decryption up to `max_keys`. Any evicted key is wiped.
    pub fn rotate(self: *KeyRing, next_key: Key) void {
        var next: KeyRing = .empty;
        next.keys.appendAssumeCapacity(next_key);
        for (self.keys.constSlice()) |existing| {
            if (next.keys.len == max_keys) break;
            if (crypto.timing_safe.eql([key_id_len]u8, existing.id, next_key.id)) continue;
            next.keys.appendAssumeCapacity(existing);
        }
        self.secureZero();
        self.* = next;
    }

    pub fn secureZero(self: *KeyRing) void {
        crypto.secureZero(u8, mem.asBytes(self));
        self.keys = .empty;
    }

    pub fn sealedLen(suite: CipherSuite) usize {
        return switch (suite) {
            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => sealed_len_sha256,
            .aes_256_gcm_sha384 => sealed_len_sha384,
        };
    }

    /// Seal a derived `TicketPsk` into caller-owned `out`.
    pub fn seal(self: *const KeyRing, params: SealParams, out: []u8) SealError!SealedTicket {
        if (self.keys.len == 0) return error.EmptyKeyRing;
        if (params.lifetime_sec == 0) return error.ZeroTicketLifetime;
        if (params.lifetime_sec > NewSessionTicket.max_ticket_lifetime_sec)
            return error.TicketLifetimeTooLong;
        if (params.server_name) |sni| if (sni.len > max_name_len) return error.ServerNameTooLong;
        if (params.alpn) |alpn| if (alpn.len > max_name_len) return error.AlpnTooLong;

        const expected_psk_len = suitePskLen(params.psk.cipher_suite);
        if (params.psk.psk.len != expected_psk_len) return error.InvalidPskLength;

        const auth_not_after_ms: i64 = params.auth_not_after_ms orelse
            params.issued_at_ms +| (@as(i64, params.lifetime_sec) * 1000);
        if (params.issued_at_ms >= auth_not_after_ms) return error.AuthLifetimeExpired;
        const remaining_ms: u64 = @intCast(auth_not_after_ms - params.issued_at_ms);
        const remaining_sec: u32 = @intCast(@min(
            remaining_ms / 1000,
            NewSessionTicket.max_ticket_lifetime_sec,
        ));
        if (remaining_sec == 0) return error.AuthLifetimeExpired;
        const effective_lifetime: u32 = @min(params.lifetime_sec, remaining_sec);

        const total_len = sealedLen(params.psk.cipher_suite);
        if (out.len < total_len) return error.BufferTooShort;

        const active = &self.keys.buffer[0];
        var header: [header_len]u8 = undefined;
        header[0] = version;
        header[1 .. 1 + key_id_len].* = active.id;
        header[1 + key_id_len .. header_len].* = params.nonce;

        var aad_buf: [max_aad_len]u8 = undefined;
        const aad = buildAad(&aad_buf, &header, params.server_name, params.alpn);

        const pt_len = plaintext_fixed_len + expected_psk_len;
        var pt_buf: [plaintext_fixed_len + 48]u8 = undefined;
        defer crypto.secureZero(u8, &pt_buf);

        var w: wire.Writer = .init(pt_buf[0..pt_len]);
        w.appendAssumeCapacity(u16, @backingInt(params.psk.cipher_suite));
        w.appendAssumeCapacity(u64, @bitCast(params.issued_at_ms));
        w.appendAssumeCapacity(u64, @bitCast(auth_not_after_ms));
        w.appendAssumeCapacity(u32, effective_lifetime);
        w.appendAssumeCapacity(u32, params.ticket_age_add);
        w.appendAssumeCapacity(u8, expected_psk_len);
        w.appendSliceAssumeCapacity(params.psk.psk.constSlice());
        assert(w.buffered().len == pt_len);

        out[0..header_len].* = header;
        const ct = out[header_len .. header_len + pt_len];
        const tag = out[header_len + pt_len .. total_len][0..tag_len];
        Aes256Gcm.encrypt(ct, tag, pt_buf[0..pt_len], aad, params.nonce, active.secret);

        return .{
            .identity = out[0..total_len],
            .lifetime_sec = effective_lifetime,
            .auth_not_after_ms = auth_not_after_ms,
        };
    }

    /// Open and validate a ticket offered in a ClientHello. Any failure
    /// (unknown key, bad tag, SNI/ALPN mismatch, expiry, skew, or age window)
    /// wipes `out` and returns false so the server falls back to a full handshake.
    pub fn open(
        self: *const KeyRing,
        query: *const ServerHandshake.PskQuery,
        policy: OpenPolicy,
        out: *OpenedTicket,
    ) bool {
        out.secureZero();
        const id = query.identity;
        if (id.len != sealed_len_sha256 and id.len != sealed_len_sha384) return false;
        if (id[0] != version) return false;
        if (query.server_name) |sni| if (sni.len > max_name_len) return false;
        if (query.selected_alpn) |alpn| if (alpn.len > max_name_len) return false;

        const key_id = id[1 .. 1 + key_id_len].*;
        const key = self.findKey(key_id) orelse return false;

        const header = id[0..header_len];
        const nonce = id[1 + key_id_len .. header_len].*;
        const pt_len = id.len - header_len - tag_len;
        const ct = id[header_len .. header_len + pt_len];
        const tag = id[header_len + pt_len ..][0..tag_len].*;

        var aad_buf: [max_aad_len]u8 = undefined;
        const aad = buildAad(&aad_buf, header, query.server_name, query.selected_alpn);

        var pt_buf: [plaintext_fixed_len + 48]u8 = undefined;
        defer crypto.secureZero(u8, &pt_buf);

        Aes256Gcm.decrypt(pt_buf[0..pt_len], ct, tag, aad, nonce, key.secret) catch return false;

        var r: wire.Reader = .init(pt_buf[0..pt_len]);
        const suite_raw = r.assumeRead(u16);
        const suite = parseCipherSuite(suite_raw) orelse return false;
        const issued_at_ms: i64 = @bitCast(r.assumeRead(u64));
        const auth_not_after_ms: i64 = @bitCast(r.assumeRead(u64));
        const lifetime_sec = r.assumeRead(u32);
        const ticket_age_add = r.assumeRead(u32);
        const psk_len = r.assumeRead(u8);

        const expected_psk_len = suitePskLen(suite);
        if (psk_len != expected_psk_len) return false;
        if (r.remaining().len != expected_psk_len) return false;
        if (lifetime_sec == 0 or lifetime_sec > NewSessionTicket.max_ticket_lifetime_sec)
            return false;

        // Enforce server-side clock skew, lifetime, and authentication deadline.
        if (issued_at_ms > policy.now_ms +| @as(i64, policy.max_future_skew_ms)) return false;
        if (policy.now_ms >= auth_not_after_ms) return false;
        const elapsed_ms: u64 = if (policy.now_ms >= issued_at_ms)
            @intCast(policy.now_ms - issued_at_ms)
        else
            0;
        const lifetime_ms: u64 = @as(u64, lifetime_sec) * 1000;
        if (elapsed_ms >= lifetime_ms) return false;
        if (policy.max_age_ms) |max_age| {
            if (elapsed_ms > max_age) return false;
        }
        if (policy.age_window_ms) |window_ms| {
            const reported_age_ms: u32 = query.obfuscated_ticket_age -% ticket_age_add;
            const diff: i128 = @as(i128, reported_age_ms) - @as(i128, elapsed_ms);
            const abs_diff: u128 = @abs(diff);
            if (abs_diff > window_ms) return false;
        }

        const psk_bytes = r.assumeReadSlice(expected_psk_len);
        out.* = .{
            .entry = .init(psk_bytes, suite),
            .issued_at_ms = issued_at_ms,
            .auth_not_after_ms = auth_not_after_ms,
            .ticket_age_add = ticket_age_add,
            .lifetime_sec = lifetime_sec,
        };
        out.entry.kind = .resumption;
        out.entry.max_early_data_size = null;
        out.entry.alpn = query.selected_alpn;
        return true;
    }

    /// Convenience adapter for `ServerHandshake.PskLookup` callbacks that need
    /// only the `PskEntry` output.
    pub fn openEntry(
        self: *const KeyRing,
        query: *const ServerHandshake.PskQuery,
        policy: OpenPolicy,
        out: *ServerHandshake.PskEntry,
    ) bool {
        var opened: OpenedTicket = .empty;
        defer opened.secureZero();
        if (!self.open(query, policy, &opened)) {
            out.secureZero();
            return false;
        }
        out.* = opened.entry;
        return true;
    }

    fn findKey(self: *const KeyRing, id: [key_id_len]u8) ?*const Key {
        for (self.keys.constSlice()) |*key| {
            if (crypto.timing_safe.eql([key_id_len]u8, key.id, id)) return key;
        }
        return null;
    }
};

fn suitePskLen(suite: CipherSuite) u8 {
    return switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => 32,
        .aes_256_gcm_sha384 => 48,
    };
}

fn parseCipherSuite(raw: u16) ?CipherSuite {
    return switch (raw) {
        @backingInt(CipherSuite.aes_128_gcm_sha256) => .aes_128_gcm_sha256,
        @backingInt(CipherSuite.aes_256_gcm_sha384) => .aes_256_gcm_sha384,
        @backingInt(CipherSuite.chacha20_poly1305_sha256) => .chacha20_poly1305_sha256,
        else => null,
    };
}

fn buildAad(
    out: *[max_aad_len]u8,
    header: *const [header_len]u8,
    server_name: ?[]const u8,
    alpn: ?[]const u8,
) []const u8 {
    var w: wire.Writer = .init(out);
    w.appendSliceAssumeCapacity(aad_domain);
    w.appendSliceAssumeCapacity(header);
    if (server_name) |sni| {
        w.appendAssumeCapacity(u8, 1);
        w.appendAssumeCapacity(u16, @intCast(sni.len));
        for (sni) |b| w.appendAssumeCapacity(u8, ascii.toLower(b));
    } else {
        w.appendAssumeCapacity(u8, 0);
        w.appendAssumeCapacity(u16, 0);
    }
    if (alpn) |proto| {
        w.appendAssumeCapacity(u8, 1);
        w.appendAssumeCapacity(u16, @intCast(proto.len));
        w.appendSliceAssumeCapacity(proto);
    } else {
        w.appendAssumeCapacity(u8, 0);
        w.appendAssumeCapacity(u16, 0);
    }
    return w.buffered();
}

fn testPsk(suite: CipherSuite, fill: u8) ServerHandshake.TicketPsk {
    var ticket: ServerHandshake.TicketPsk = .init(suite, .{0});
    const len = suitePskLen(suite);
    var bytes: [48]u8 = @splat(fill);
    ticket.psk.appendSliceAssumeCapacity(bytes[0..len]);
    return ticket;
}

// RFC 8446 §4.6.1 — stateless tickets round-trip for both SHA-256 and SHA-384
// suites within the 256-byte identity cap, and keep 0-RTT disabled by default.
test "ticket: seal and open round trip for SHA-256 and SHA-384" {
    const key: Key = .{ .id = .{ 1, 2, 3, 4 }, .secret = @splat(0xaa) };
    var ring: KeyRing = .init(key);
    defer ring.secureZero();

    inline for (.{
        .{ CipherSuite.aes_128_gcm_sha256, sealed_len_sha256 },
        .{ CipherSuite.chacha20_poly1305_sha256, sealed_len_sha256 },
        .{ CipherSuite.aes_256_gcm_sha384, sealed_len_sha384 },
    }) |case| {
        var psk = testPsk(case[0], 0x55);
        defer psk.secureZero();
        var buf: [max_sealed_len]u8 = undefined;
        const sealed = try ring.seal(.{
            .psk = &psk,
            .nonce = @splat(0x11),
            .ticket_age_add = 0x22334455,
            .issued_at_ms = 1_000_000,
            .lifetime_sec = 3600,
            .server_name = "Api.Example.COM",
            .alpn = "h2",
        }, &buf);
        try testing.expectEqual(@as(usize, case[1]), sealed.identity.len);
        try testing.expectEqual(@as(u32, 3600), sealed.lifetime_sec);

        const query: ServerHandshake.PskQuery = .{
            .identity = sealed.identity,
            .obfuscated_ticket_age = 0x22334455 +% 5000,
            .server_name = "api.example.com",
            .selected_alpn = "h2",
        };
        var opened: OpenedTicket = .empty;
        defer opened.secureZero();
        try testing.expect(ring.open(&query, .{
            .now_ms = 1_005_000,
            .age_window_ms = 2000,
        }, &opened));
        try testing.expectEqual(case[0], opened.entry.cipher_suite);
        try testing.expectEqualSlices(u8, psk.psk.constSlice(), opened.entry.pskSlice());
        try testing.expectEqual(@as(?u32, null), opened.entry.max_early_data_size);
        try testing.expectEqualStrings("h2", opened.entry.alpn.?);
    }
}

// RFC 8446 §4.6.1 — SNI and ALPN are authenticated in AAD; cross-SNI,
// cross-ALPN, and tampered tickets decline cleanly.
test "ticket: rejects SNI mismatch, ALPN mismatch, and tampered bytes" {
    var ring: KeyRing = .init(.{ .id = .{ 9, 8, 7, 6 }, .secret = @splat(0x33) });
    defer ring.secureZero();
    var psk = testPsk(.aes_128_gcm_sha256, 0x77);
    defer psk.secureZero();
    var buf: [max_sealed_len]u8 = undefined;
    const sealed = try ring.seal(.{
        .psk = &psk,
        .nonce = @splat(0x22),
        .ticket_age_add = 100,
        .issued_at_ms = 50_000,
        .lifetime_sec = 600,
        .server_name = "a.example.test",
        .alpn = "postgresql",
    }, &buf);

    var opened: OpenedTicket = .empty;
    defer opened.secureZero();

    // Wrong SNI
    try testing.expect(!ring.open(&.{
        .identity = sealed.identity,
        .obfuscated_ticket_age = 100,
        .server_name = "b.example.test",
        .selected_alpn = "postgresql",
    }, .{ .now_ms = 50_000 }, &opened));

    // Missing SNI
    try testing.expect(!ring.open(&.{
        .identity = sealed.identity,
        .obfuscated_ticket_age = 100,
        .server_name = null,
        .selected_alpn = "postgresql",
    }, .{ .now_ms = 50_000 }, &opened));

    // Wrong ALPN
    try testing.expect(!ring.open(&.{
        .identity = sealed.identity,
        .obfuscated_ticket_age = 100,
        .server_name = "a.example.test",
        .selected_alpn = "h2",
    }, .{ .now_ms = 50_000 }, &opened));

    // Tampered ciphertext byte
    var bad = buf;
    bad[header_len + 5] ^= 0x01;
    try testing.expect(!ring.open(&.{
        .identity = bad[0..sealed.identity.len],
        .obfuscated_ticket_age = 100,
        .server_name = "a.example.test",
        .selected_alpn = "postgresql",
    }, .{ .now_ms = 50_000 }, &opened));

    // Tampered tag byte
    var bad_tag = buf;
    bad_tag[sealed.identity.len - 1] ^= 0x80;
    try testing.expect(!ring.open(&.{
        .identity = bad_tag[0..sealed.identity.len],
        .obfuscated_ticket_age = 100,
        .server_name = "a.example.test",
        .selected_alpn = "postgresql",
    }, .{ .now_ms = 50_000 }, &opened));
}

// RFC 8446 §4.6.1 — key rotation seals with the new key, still opens retired
// keys in the ring, and rejects tickets once their key is evicted.
test "ticket: key rotation accepts retained keys and rejects evicted keys" {
    var ring: KeyRing = .init(.{ .id = .{ 0, 0, 0, 1 }, .secret = @splat(0x11) });
    defer ring.secureZero();
    var psk = testPsk(.aes_128_gcm_sha256, 0x42);
    defer psk.secureZero();
    var buf: [max_sealed_len]u8 = undefined;
    const sealed = try ring.seal(.{
        .psk = &psk,
        .nonce = @splat(0x01),
        .ticket_age_add = 7,
        .issued_at_ms = 1000,
        .lifetime_sec = 3600,
    }, &buf);

    // Rotate once: key 1 still retained at index 1.
    ring.rotate(.{ .id = .{ 0, 0, 0, 2 }, .secret = @splat(0x22) });
    var opened: OpenedTicket = .empty;
    defer opened.secureZero();
    const query: ServerHandshake.PskQuery = .{
        .identity = sealed.identity,
        .obfuscated_ticket_age = 7,
        .server_name = null,
        .selected_alpn = null,
    };
    try testing.expect(ring.open(&query, .{ .now_ms = 2000 }, &opened));

    // Rotate past max_keys: key 1 evicted and rejected.
    ring.rotate(.{ .id = .{ 0, 0, 0, 3 }, .secret = @splat(0x33) });
    ring.rotate(.{ .id = .{ 0, 0, 0, 4 }, .secret = @splat(0x44) });
    ring.rotate(.{ .id = .{ 0, 0, 0, 5 }, .secret = @splat(0x55) });
    try testing.expect(!ring.open(&query, .{ .now_ms = 2000 }, &opened));
}

// RFC 8446 §4.6.1 — server expiry, future skew, optional age-window checks,
// and total authentication-lifetime clamping across re-issued tickets.
test "ticket: expiry, age window, and reissue auth deadline" {
    var ring: KeyRing = .init(.{ .id = .{ 0xa1, 0xb2, 0xc3, 0xd4 }, .secret = @splat(0x99) });
    defer ring.secureZero();
    var psk = testPsk(.aes_128_gcm_sha256, 0x33);
    defer psk.secureZero();
    var buf: [max_sealed_len]u8 = undefined;
    const age_add: u32 = 0xffff_ff00;
    const sealed = try ring.seal(.{
        .psk = &psk,
        .nonce = @splat(0x44),
        .ticket_age_add = age_add,
        .issued_at_ms = 100_000,
        .lifetime_sec = 60,
    }, &buf);

    var opened: OpenedTicket = .empty;
    defer opened.secureZero();

    // Expired at issued_at + 60s
    try testing.expect(!ring.open(&.{
        .identity = sealed.identity,
        .obfuscated_ticket_age = age_add +% 60_000,
        .server_name = null,
        .selected_alpn = null,
    }, .{ .now_ms = 160_000 }, &opened));

    // Future beyond skew rejected
    try testing.expect(!ring.open(&.{
        .identity = sealed.identity,
        .obfuscated_ticket_age = age_add,
        .server_name = null,
        .selected_alpn = null,
    }, .{ .now_ms = 10_000, .max_future_skew_ms = 5_000 }, &opened));

    // Client age outside window rejected, inside window (with u32 wrap!) accepted
    try testing.expect(!ring.open(&.{
        .identity = sealed.identity,
        .obfuscated_ticket_age = age_add +% 1_000,
        .server_name = null,
        .selected_alpn = null,
    }, .{ .now_ms = 120_000, .age_window_ms = 5_000 }, &opened));
    try testing.expect(ring.open(&.{
        .identity = sealed.identity,
        .obfuscated_ticket_age = age_add +% 19_500,
        .server_name = null,
        .selected_alpn = null,
    }, .{ .now_ms = 120_000, .age_window_ms = 5_000 }, &opened));

    // Re-issue clamps lifetime to remaining auth_not_after_ms (40s left)
    var buf2: [max_sealed_len]u8 = undefined;
    const reissued = try ring.seal(.{
        .psk = &psk,
        .nonce = @splat(0x45),
        .ticket_age_add = 123,
        .issued_at_ms = 120_000,
        .lifetime_sec = 3600,
        .auth_not_after_ms = opened.auth_not_after_ms,
    }, &buf2);
    try testing.expectEqual(@as(u32, 40), reissued.lifetime_sec);
    try testing.expectEqual(opened.auth_not_after_ms, reissued.auth_not_after_ms);

    // Past auth_not_after_ms cannot re-issue
    try testing.expectError(error.AuthLifetimeExpired, ring.seal(.{
        .psk = &psk,
        .nonce = @splat(0x46),
        .ticket_age_add = 124,
        .issued_at_ms = 160_000,
        .lifetime_sec = 3600,
        .auth_not_after_ms = opened.auth_not_after_ms,
    }, &buf2));
}
