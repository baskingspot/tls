//! TLS 1.3 record protection — one direction of a TLS connection (read or write).
//!
//! Composes record framing, nonce construction, and AEAD to implement
//! TLSCiphertext encrypt/decrypt. RFC 8446 §5.2

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const stdx = @import("stdx");

const aead_mod = @import("aead.zig");
const Aead = aead_mod.Aead;
const Aes128GcmKey = aead_mod.Aes128GcmKey;
const Aes256GcmKey = aead_mod.Aes256GcmKey;
const ChaCha20Poly1305Key = aead_mod.ChaCha20Poly1305Key;
const construct = aead_mod.construct;
const AeadContext = aead_mod.Context;
const AeadError = aead_mod.Error;
const Iv = aead_mod.Iv;
const Tag = aead_mod.Tag;
const tag_len = aead_mod.tag_len;
const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const frame = @import("frame.zig");
const ContentType = frame.ContentType;
const Header = frame.Header;
const fuzz_compat = @import("fuzz_compat.zig");
const memx = @import("memx.zig");

const RecordLayer = @This();

pub const DecryptedRecord = struct {
    content_type: ContentType,
    /// Subslice of the caller-provided output buffer — no copy.
    content: []u8,
};

/// Linux kTLS cipher type values from include/uapi/linux/tls.h.
/// These are kernel UAPI values, not TLS cipher-suite code points.
pub const KtlsCipherType = enum(u16) {
    aes_gcm_128 = 51,
    aes_gcm_256 = 52,
    chacha20_poly1305 = 54,
};

/// TLS 1.3 traffic-key material packed for a caller that wants to configure
/// Linux kTLS. This is a value type: it copies secret material out of the
/// record layer so callers never borrow slices into state that deinit() will
/// secure-zero.
pub const KtlsInfo = struct {
    version: u16,
    cipher_type: KtlsCipherType,
    key: [32]u8,
    key_len: u8,
    salt: [4]u8,
    salt_len: u8,
    iv: [12]u8,
    iv_len: u8,
    rec_seq: [8]u8,

    /// A TLS 1.3 snapshot with zeroed key, salt, and IV; the caller fills the
    /// secret and nonce bytes it needs. `version` is fixed at 0x0304.
    pub fn init(
        cipher_type: KtlsCipherType,
        key_len: u8,
        salt_len: u8,
        iv_len: u8,
        rec_seq: [8]u8,
    ) KtlsInfo {
        return .{
            .version = 0x0304,
            .cipher_type = cipher_type,
            .key = @splat(0),
            .key_len = key_len,
            .salt = @splat(0),
            .salt_len = salt_len,
            .iv = @splat(0),
            .iv_len = iv_len,
            .rec_seq = rec_seq,
        };
    }

    /// Erase the exported traffic key, IV, and sequence snapshot.
    /// The snapshot is invalid after this call.
    pub fn secureZero(self: *KtlsInfo) void {
        std.crypto.secureZero(u8, mem.asBytes(self));
    }
};

/// Bytes added to plaintext length to produce the encrypted wire record.
/// Accounts for the 5-byte header, content type byte, and 16-byte AEAD tag.
pub const overhead = frame.header_len + 1 + tag_len;

pub const Direction = enum { encrypt, decrypt };

/// One direction of a record layer. `Tx` owns only an encrypt context and
/// `Rx` only a decrypt context, so each direction carries no raw key copy, no
/// cached usage-limit integer, and no duplicate cipher-suite tag beyond the
/// packed `suite` field.
fn Directional(comptime direction: Direction) type {
    const encrypting = direction == .encrypt;
    const ContextType = if (encrypting) aead_mod.EncryptContext else aead_mod.DecryptContext;
    return struct {
        const Self = @This();

        ctx: ContextType,
        seq: u64,
        iv: Iv,
        /// RFC 8449 §4 — the TLSInnerPlaintext cap, including its content-type byte.
        inner_limit: u16,
        suite: CipherSuite,

        pub fn init(aead_: *const Aead, iv_: Iv) AeadError!Self {
            return Self.initLimited(aead_, iv_, frame.max_plaintext_len + 1);
        }

        pub fn initLimited(aead_: *const Aead, iv_: Iv, inner_limit: u16) AeadError!Self {
            assert(inner_limit >= 64);
            assert(inner_limit <= frame.max_plaintext_len + 1);
            const suite = aead_.suite();
            return .{
                .ctx = if (comptime encrypting)
                    try aead_mod.initEncryptContext(suite, aead_.keyBytes())
                else
                    try aead_mod.initDecryptContext(suite, aead_.keyBytes()),
                .seq = 0,
                .iv = iv_,
                .inner_limit = inner_limit,
                .suite = suite,
            };
        }

        // Traffic key material is deliberately left caller-visible as zeroed bytes for audit tests.
        // ziglint-ignore: Z030
        pub fn deinit(self: *Self) void {
            self.ctx.deinit();
            std.crypto.secureZero(u8, mem.asBytes(self));
        }

        /// Zero every byte of this layer WITHOUT releasing the backend context.
        /// For ownership transfers (`ServerHandshake.extractEstablished`): the
        /// copy that moved out owns the context and stays live; these are the
        /// bytes left behind, which on inline-context backends (AWS-LC,
        /// BoringSSL) hold the live traffic keys and on OpenSSL hold the
        /// key/IV duplicates plus now-stale context pointers.
        pub fn secureZeroMovedFrom(self: *Self) void {
            std.crypto.secureZero(u8, mem.asBytes(self));
        }

        fn checkSequenceOverflow(self: *const Self) error{SequenceNumberOverflow}!void {
            if (self.seq == math.maxInt(u64)) {
                @branchHint(.cold);
                return error.SequenceNumberOverflow;
            }
        }

        fn checkEncryptLimit(
            self: *const Self,
            content_type: ContentType,
        ) (error{ SequenceNumberOverflow, KeyUpdateRequired })!void {
            try self.checkSequenceOverflow();
            // RFC 8446 §5.5 — the AEAD confidentiality limit protects
            // application data. KeyUpdate (the recovery path) and alerts must
            // stay encryptable at/near the limit, so only application_data
            // checks the limit; all records still stop at the u64 wrap.
            if (content_type == .application_data and
                self.seq >= aead_mod.keyUsageLimit(self.suite))
            {
                @branchHint(.cold);
                return error.KeyUpdateRequired;
            }
        }

        pub const encrypt = if (encrypting) encryptImpl else void;
        pub const encryptPrepared = if (encrypting) encryptPreparedImpl else void;
        pub const decrypt = if (!encrypting) decryptImpl else void;
        /// RFC 8446 §5.5 — true when the next application-data record would
        /// reach the suite's AEAD usage limit, so a rekey should be sent first.
        pub const keyUpdateDue = if (encrypting) keyUpdateDueImpl else void;

        fn encryptImpl(
            self: *Self,
            content_type: ContentType,
            content: []const u8,
            out: []u8,
        ) EncryptError![]u8 {
            try self.checkEncryptLimit(content_type);
            if (content.len > @as(usize, self.inner_limit) - 1) return error.PlaintextTooLarge;

            const inner_len = content.len + 1; // content + type byte
            const total = frame.header_len + inner_len + tag_len;
            if (out.len < total) return error.BufferTooShort;

            const inner = out[frame.header_len..][0..inner_len];
            @memcpy(inner[0..content.len], content);
            return self.encryptPreparedImpl(content_type, content.len, out);
        }

        fn encryptPreparedImpl(
            self: *Self,
            content_type: ContentType,
            content_len: usize,
            out: []u8,
        ) EncryptError![]u8 {
            try self.checkEncryptLimit(content_type);
            if (content_len > @as(usize, self.inner_limit) - 1) return error.PlaintextTooLarge;

            const inner_len = content_len + 1;
            const total = frame.header_len + inner_len + tag_len;
            if (out.len < total) return error.BufferTooShort;

            const inner = out[frame.header_len..][0..inner_len];
            var tag: Tag = undefined;

            const header: Header = .init(.application_data, @intCast(inner_len + tag_len));
            const hdr = out[0..frame.header_len];
            hdr.* = mem.toBytes(header);
            inner[content_len] = @backingInt(content_type);

            const npub = construct(&self.iv, self.seq);
            try aead_mod.encryptWith(&self.ctx, inner, &tag, inner, hdr, &npub);
            out[frame.header_len + inner_len ..][0..tag_len].* = tag.data;

            self.seq += 1;
            return out[0..total];
        }

        fn keyUpdateDueImpl(self: *const Self) bool {
            return self.seq >= aead_mod.keyUsageLimit(self.suite) - 1;
        }

        fn decryptImpl(self: *Self, buf: []u8) DecryptError!DecryptedRecord {
            // RFC 8446 §5.5 — the usage limit is the sender's obligation; RX
            // accepts authentic records from a peer that rekeys later or not
            // at all. Only the u64 sequence wrap is enforced here.
            try self.checkSequenceOverflow();

            const hdr = try frame.parseHeader(buf);
            if (hdr.content_type != .application_data) {
                @branchHint(.cold);
                return error.UnexpectedContentType;
            }

            const payload_len = hdr.length();
            if (buf.len - frame.header_len < payload_len) {
                @branchHint(.cold);
                return error.BufferTooShort;
            }
            if (payload_len <= tag_len) {
                @branchHint(.cold);
                return error.RecordTooShort;
            }

            const ct_len = payload_len - tag_len;
            if (ct_len > self.inner_limit) {
                @branchHint(.cold);
                return error.RecordTooLarge;
            }
            const payload = buf[frame.header_len..][0..payload_len];
            const inner = payload[0..ct_len];
            const tag: Tag = .init(payload[ct_len..][0..tag_len].*);

            const npub = construct(&self.iv, self.seq);
            try aead_mod.decryptWith(
                &self.ctx,
                inner,
                inner,
                &tag,
                buf[0..frame.header_len],
                &npub,
            );

            self.seq += 1;

            const i = stdx.mem.lastIndexOfNonZero(inner) orelse return error.InvalidInnerPlaintext;
            return .{
                .content_type = @fromBackingInt(inner[i]),
                .content = inner[0..i],
            };
        }
    };
}

/// A unidirectional send record layer.
pub const Tx = Directional(.encrypt);
/// A unidirectional receive record layer.
pub const Rx = Directional(.decrypt);

aead: Aead,
iv: Iv,
seq: u64,
/// RFC 8449 §4 — the TLSInnerPlaintext cap, including its content-type byte.
inner_limit: u16,
ctx: AeadContext,

pub fn init(aead_: *const Aead, iv_: Iv) AeadError!RecordLayer {
    return .initLimited(aead_, iv_, frame.max_plaintext_len + 1);
}

pub fn initLimited(aead_: *const Aead, iv_: Iv, inner_limit: u16) AeadError!RecordLayer {
    assert(inner_limit >= 64);
    assert(inner_limit <= frame.max_plaintext_len + 1);
    return .{
        .aead = aead_.*,
        .iv = iv_,
        .seq = 0,
        .inner_limit = inner_limit,
        .ctx = try .init(aead_),
    };
}

// Traffic key material is deliberately left caller-visible as zeroed bytes for audit tests.
// ziglint-ignore: Z030
pub fn deinit(self: *RecordLayer) void {
    self.ctx.deinit();
    std.crypto.secureZero(u8, mem.asBytes(self));
}

/// Zero every byte of this layer — key material, IV, sequence — WITHOUT
/// releasing the backend context.
pub fn secureZeroMovedFrom(self: *RecordLayer) void {
    std.crypto.secureZero(u8, mem.asBytes(self));
}

pub fn clone(self: *const RecordLayer) AeadError!RecordLayer {
    var copy: RecordLayer = try .initLimited(&self.aead, self.iv, self.inner_limit);
    copy.seq = self.seq;
    return copy;
}

/// Pack traffic-key material, base IV, and sequence number for Linux kTLS.
/// RFC 8446 §5.3 constructs the per-record nonce from the 12-byte IV XOR
/// sequence number; Linux kTLS splits AES-GCM IVs into a 4-byte salt and
/// 8-byte IV but uses the same nonce construction.
pub fn ktlsInfoFromKey(aead_: *const Aead, iv_: Iv, seq: u64) KtlsInfo {
    const suite = aead_.suite();
    const rec_seq = memx.toBytes(u64, seq);
    var info: KtlsInfo = switch (suite) {
        .aes_128_gcm_sha256 => .init(
            .aes_gcm_128,
            @sizeOf(Aes128GcmKey),
            4,
            8,
            rec_seq,
        ),
        .aes_256_gcm_sha384 => .init(
            .aes_gcm_256,
            @sizeOf(Aes256GcmKey),
            4,
            8,
            rec_seq,
        ),
        .chacha20_poly1305_sha256 => .init(
            .chacha20_poly1305,
            @sizeOf(ChaCha20Poly1305Key),
            0,
            12,
            rec_seq,
        ),
    };

    switch (suite) {
        .aes_128_gcm_sha256 => info.key[0..@sizeOf(Aes128GcmKey)].* =
            aead_.aes_128_gcm_sha256.data,
        .aes_256_gcm_sha384 => info.key[0..@sizeOf(Aes256GcmKey)].* =
            aead_.aes_256_gcm_sha384.data,
        .chacha20_poly1305_sha256 => info.key[0..@sizeOf(ChaCha20Poly1305Key)].* =
            aead_.chacha20_poly1305_sha256.data,
    }
    switch (suite) {
        .aes_128_gcm_sha256, .aes_256_gcm_sha384 => {
            info.salt = iv_.data[0..4].*;
            info.iv[0..8].* = iv_.data[4..12].*;
        },
        .chacha20_poly1305_sha256 => info.iv = iv_.data,
    }
    return info;
}

/// Export the current traffic key, base IV, and sequence number for caller-side
/// Linux kTLS setup.
pub fn ktlsInfo(self: *const RecordLayer) KtlsInfo {
    return ktlsInfoFromKey(&self.aead, self.iv, self.seq);
}

pub const DecryptError = frame.ParseError || AeadError || error{
    UnexpectedContentType,
    RecordTooShort,
    SequenceNumberOverflow,
    InvalidInnerPlaintext,
};

pub const EncryptError = AeadError || error{
    /// `out` is smaller than the resulting record.
    BufferTooShort,
    /// 2^64 records sent on this layer (RFC 8446 §5.5).
    SequenceNumberOverflow,
    /// Application data reached the AEAD usage limit for this traffic key
    /// (RFC 8446 §5.5). Send KeyUpdate(update_not_requested) before the next
    /// application-data record; KeyUpdate and alert records remain sendable.
    KeyUpdateRequired,
    /// `content` exceeds the per-record plaintext limit (RFC 8446 §5.2); the
    /// caller must fragment into multiple records.
    PlaintextTooLarge,
};

/// Decrypt a TLSCiphertext record in place.
///
/// `buf` must contain the full record as received from the wire
/// (header + encrypted payload). Decryption overwrites the ciphertext
/// portion of `buf` with the plaintext. The returned `DecryptedRecord.content`
/// is a subslice of `buf` — no allocation, no copy.
///
/// Sequence number increments only on successful authentication.
///
/// On `error.AuthenticationFailed`, the whole ciphertext region of `buf` is
/// zeroed. Callers must not inspect, log, or reuse its contents after this error.
///
/// RFC 8446 §5.2
pub fn decrypt(self: *RecordLayer, buf: []u8) DecryptError!DecryptedRecord {
    // RFC 8446 §5.5 — the sender enforces the AEAD usage limit; RX only
    // refuses a sequence number that would wrap.
    try self.checkSequenceOverflow();

    const hdr = try frame.parseHeader(buf);
    // RecordLayer is scoped to the post-handshake application data path.
    // All encrypted records on the wire are application_data (RFC 8446 §5.2).
    // The handshake layer handles pre-handshake record types, including
    // silently discarding change_cipher_spec (RFC 8446 §D.4).
    if (hdr.content_type != .application_data) {
        @branchHint(.cold);
        return error.UnexpectedContentType;
    }

    const payload_len = hdr.length();
    if (buf.len - frame.header_len < payload_len) {
        @branchHint(.cold);
        return error.BufferTooShort;
    }
    if (payload_len <= tag_len) {
        @branchHint(.cold);
        return error.RecordTooShort;
    }

    const ct_len = payload_len - tag_len;
    // RFC 8446 §5.2 and RFC 8449 §4 — the public ciphertext length bounds the
    // TLSInnerPlaintext before authentication, so an oversized peer record gets
    // record_overflow without spending an AEAD operation on it.
    if (ct_len > self.inner_limit) {
        @branchHint(.cold);
        return error.RecordTooLarge;
    }
    const payload = buf[frame.header_len..][0..payload_len];
    const inner = payload[0..ct_len];
    const tag: Tag = .init(payload[ct_len..][0..tag_len].*);

    const npub = construct(&self.iv, self.seq);
    // Decrypt in place: inner holds ciphertext on entry, plaintext on exit.
    try self.aead.decrypt(&self.ctx, inner, inner, &tag, buf[0..frame.header_len], &npub);

    self.seq += 1;

    // RFC 8446 §5.2: last non-zero byte is the real ContentType.
    const i = stdx.mem.lastIndexOfNonZero(inner) orelse return error.InvalidInnerPlaintext;
    return .{
        .content_type = @fromBackingInt(inner[i]),
        .content = inner[0..i],
    };
}

/// Encrypt a TLS record in place into `buf`.
///
/// Writes the full TLSCiphertext record into `buf`: 5-byte header, ciphertext,
/// and authentication tag. `buf` must be at least
/// `frame.header_len + content.len + 1 + tag_len` bytes.
///
/// Returns the number of bytes written.
///
/// RFC 8446 §5.2
pub fn encrypt(
    self: *RecordLayer,
    content_type: ContentType,
    content: []const u8,
    out: []u8,
) EncryptError![]u8 {
    try self.checkEncryptLimit(content_type);
    if (content.len > @as(usize, self.inner_limit) - 1) return error.PlaintextTooLarge;

    const inner_len = content.len + 1; // content + type byte
    const total = frame.header_len + inner_len + tag_len;
    if (out.len < total) return error.BufferTooShort;

    const inner = out[frame.header_len..][0..inner_len];

    // Write TLSInnerPlaintext: content || real ContentType byte.
    @memcpy(inner[0..content.len], content);
    return self.encryptPrepared(content_type, content.len, out);
}

/// Encrypt a TLS record after the caller has already written plaintext into
/// `out[5..][0..content_len]`. This avoids the plaintext copy in `encrypt` for
/// producers that can serialize directly into the record buffer.
pub fn encryptPrepared(
    self: *RecordLayer,
    content_type: ContentType,
    content_len: usize,
    out: []u8,
) EncryptError![]u8 {
    try self.checkEncryptLimit(content_type);
    if (content_len > @as(usize, self.inner_limit) - 1) return error.PlaintextTooLarge;

    const inner_len = content_len + 1;
    const total = frame.header_len + inner_len + tag_len;
    if (out.len < total) return error.BufferTooShort;

    const inner = out[frame.header_len..][0..inner_len];
    var tag: Tag = undefined;

    const header: Header = .init(.application_data, @intCast(inner_len + tag_len));
    const hdr = out[0..frame.header_len];
    hdr.* = mem.toBytes(header);
    inner[content_len] = @backingInt(content_type);

    const npub = construct(&self.iv, self.seq);
    try self.aead.encrypt(&self.ctx, inner, &tag, inner, hdr, &npub);
    out[frame.header_len + inner_len ..][0..tag_len].* = tag.data;

    self.seq += 1;
    return out[0..total];
}

fn checkSequenceOverflow(self: *const RecordLayer) error{SequenceNumberOverflow}!void {
    if (self.seq == math.maxInt(u64)) {
        @branchHint(.cold);
        return error.SequenceNumberOverflow;
    }
}

fn checkEncryptLimit(
    self: *const RecordLayer,
    content_type: ContentType,
) (error{ SequenceNumberOverflow, KeyUpdateRequired })!void {
    try self.checkSequenceOverflow();
    // RFC 8446 §5.5 — see `Directional.checkEncryptLimit`: the limit applies
    // to application data so KeyUpdate and alerts remain sendable at the limit.
    if (content_type == .application_data and
        self.seq >= aead_mod.keyUsageLimit(self.aead.suite()))
    {
        @branchHint(.cold);
        return error.KeyUpdateRequired;
    }
}

/// RFC 8446 §5.5 — true when the next application-data record would reach the
/// suite's AEAD usage limit, so a rekey should be sent first.
pub fn keyUpdateDue(self: *const RecordLayer) bool {
    return self.seq >= aead_mod.keyUsageLimit(self.aead.suite()) - 1;
}

// RFC 8446 §5.2 — record protection

test "encrypt: buffer too short" {
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rl.deinit();
    var buf: [4]u8 = undefined;
    try testing.expectError(error.BufferTooShort, rl.encrypt(.application_data, "hello", &buf));
}

test "encrypt: sequence number overflow" {
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rl.deinit();
    rl.seq = math.maxInt(u64);
    var buf: [64]u8 = undefined;
    try testing.expectError(
        error.SequenceNumberOverflow,
        rl.encrypt(.application_data, "hello", &buf),
    );
}

// RFC 8446 §5.5 — endpoints cannot protect more records than the AEAD usage limit permits.
// RFC 8446 §7.1 — traffic keys are secret keying material and are cleared on teardown.
test "deinit: clears caller-visible traffic key material" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    rl.deinit();
    try testing.expectEqualSlices(u8, &(@as([@sizeOf(Aead)]u8, @splat(0))), mem.asBytes(&rl.aead));
    try testing.expectEqualSlices(u8, &Iv.zero.data, &rl.iv.data);
    try testing.expectEqual(@as(u64, 0), rl.seq);
    try testing.expectEqual(@as(u16, 0), rl.inner_limit);
}

// RFC 8446 §5.3 — Linux kTLS AES-GCM salt/IV split reconstructs the TLS 1.3 nonce.
test "ktlsInfo: AES-GCM salt and IV reconstruct RFC 8446 nonce" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(.{
        0x00, 0x01, 0x02, 0x03,
        0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b,
    });
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rl.deinit();
    rl.seq = 0x0102030405060708;

    var info = rl.ktlsInfo();
    defer info.secureZero();
    try testing.expectEqual(@as(u16, 0x0304), info.version);
    try testing.expectEqual(KtlsCipherType.aes_gcm_128, info.cipher_type);
    try testing.expectEqual(@as(u8, 16), info.key_len);
    try testing.expectEqual(@as(u8, 4), info.salt_len);
    try testing.expectEqual(@as(u8, 8), info.iv_len);
    try testing.expectEqualSlices(u8, &key.data, info.key[0..info.key_len]);
    try testing.expectEqualSlices(u8, iv.data[0..4], &info.salt);
    try testing.expectEqualSlices(u8, iv.data[4..12], info.iv[0..info.iv_len]);
    try testing.expectEqualSlices(u8, &memx.toBytes(u64, rl.seq), &info.rec_seq);

    var kernel_nonce: [12]u8 = undefined;
    kernel_nonce[0..4].* = info.salt;
    kernel_nonce[4..12].* = info.iv[0..8].*;
    for (kernel_nonce[4..12], info.rec_seq) |*byte, seq_byte| byte.* ^= seq_byte;

    const expected = construct(&iv, rl.seq);
    try testing.expectEqualSlices(u8, &expected.data, &kernel_nonce);
}

// Linux kTLS UAPI values are not TLS cipher-suite code points.
test "ktlsInfo: cipher type uses Linux UAPI values" {
    var aes256: RecordLayer = try .init(&.{ .aes_256_gcm_sha384 = .init(@splat(0x22)) }, .zero);
    defer aes256.deinit();
    var chacha: RecordLayer = try .init(
        &.{ .chacha20_poly1305_sha256 = .init(@splat(0x33)) },
        .zero,
    );
    defer chacha.deinit();

    var aes_info = aes256.ktlsInfo();
    defer aes_info.secureZero();
    var chacha_info = chacha.ktlsInfo();
    defer chacha_info.secureZero();
    try testing.expectEqual(KtlsCipherType.aes_gcm_256, aes_info.cipher_type);
    try testing.expectEqual(@as(u16, 52), @backingInt(aes_info.cipher_type));
    try testing.expectEqual(KtlsCipherType.chacha20_poly1305, chacha_info.cipher_type);
    try testing.expectEqual(@as(u16, 54), @backingInt(chacha_info.cipher_type));
    try testing.expectEqual(@as(u8, 0), chacha_info.salt_len);
    try testing.expectEqual(@as(u8, 12), chacha_info.iv_len);
}

// RFC 8446 §7.1 — exported kTLS key material is copied before RecordLayer zeroes itself.
test "ktlsInfo: exported key material survives RecordLayer deinit" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, .zero);
    var info = rl.ktlsInfo();
    defer info.secureZero();
    rl.deinit();
    try testing.expectEqualSlices(u8, &key.data, info.key[0..info.key_len]);
}

test "KtlsInfo.secureZero erases exported traffic material" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, .zero);
    defer rl.deinit();
    var info = rl.ktlsInfo();
    info.secureZero();
    try testing.expect(mem.allEqual(u8, mem.asBytes(&info), 0));
}

// RFC 8446 §5.5 — the AEAD usage limit blocks further application data on TX
// but leaves KeyUpdate and alerts sendable at the limit; RX does not enforce
// the sender's limit, only the u64 sequence wrap.
test "usage limit: TX blocks app data but allows KeyUpdate and alerts; RX accepts peer records" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    const limit = aead_mod.keyUsageLimit(.aes_128_gcm_sha256);
    const aead_cfg: Aead = .{ .aes_128_gcm_sha256 = key };
    var tx: RecordLayer.Tx = try .init(&aead_cfg, iv);
    defer tx.deinit();
    var rx: RecordLayer.Rx = try .init(&aead_cfg, iv);
    defer rx.deinit();
    var buf: [frame.header_len + 16 + 1 + tag_len]u8 = undefined;

    tx.seq = limit - 2;
    try testing.expect(!tx.keyUpdateDue());
    tx.seq = limit - 1;
    try testing.expect(tx.keyUpdateDue());
    tx.seq = limit;
    try testing.expectError(error.KeyUpdateRequired, tx.encrypt(.application_data, "hello", &buf));
    try testing.expect(tx.keyUpdateDue());

    // KeyUpdate and alert records remain encryptable at the limit, so the
    // connection has a recovery path.
    const ku_msg = [_]u8{ 0x18, 0, 0, 1, 0 };
    _ = try tx.encrypt(.handshake, &ku_msg, &buf);
    try testing.expectEqual(@as(u64, limit + 1), tx.seq);
    _ = try tx.encrypt(.alert, &.{ 1, 0 }, &buf);
    try testing.expectEqual(@as(u64, limit + 2), tx.seq);

    // An authentic peer record at the sender's usage limit still decrypts.
    var wire: [frame.header_len + 5 + 1 + tag_len]u8 = undefined;
    const inner = wire[frame.header_len..][0 .. 5 + 1];
    @memcpy(inner[0..5], "hello");
    inner[5] = @backingInt(ContentType.application_data);
    const header: Header = .init(.application_data, @intCast(inner.len + tag_len));
    wire[0..frame.header_len].* = mem.toBytes(header);
    var tag: Tag = undefined;
    const npub = construct(&tx.iv, limit);
    try aead_mod.encryptWith(&tx.ctx, inner, &tag, inner, wire[0..frame.header_len], &npub);
    wire[frame.header_len + inner.len ..][0..tag_len].* = tag.data;
    rx.seq = limit;
    const dec = try rx.decrypt(&wire);
    try testing.expectEqual(.application_data, dec.content_type);
    try testing.expectEqualSlices(u8, "hello", dec.content);
    try testing.expectEqual(@as(u64, limit + 1), rx.seq);

    // RX still refuses the u64 sequence wrap.
    rx.seq = math.maxInt(u64);
    try testing.expectError(error.SequenceNumberOverflow, rx.decrypt(&wire));
}

// RFC 8446 §5.2, §5.5, §9.1 — directional layers protect one direction each
// and enforce the suite's AEAD usage limit without stored limit state.
test "Tx/Rx: round-trip and per-suite usage limit" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    const aead_cfg: Aead = .{ .aes_128_gcm_sha256 = key };
    var tx: RecordLayer.Tx = try .init(&aead_cfg, iv);
    defer tx.deinit();
    var rx: RecordLayer.Rx = try .init(&aead_cfg, iv);
    defer rx.deinit();

    var wire: [frame.header_len + 16 + 1 + tag_len]u8 = undefined;
    const record = try tx.encrypt(.application_data, "hello", &wire);
    const dec = try rx.decrypt(record);
    try testing.expectEqual(.application_data, dec.content_type);
    try testing.expectEqualSlices(u8, "hello", dec.content);
    try testing.expectEqual(@as(u64, 1), tx.seq);
    try testing.expectEqual(@as(u64, 1), rx.seq);

    tx.seq = aead_mod.keyUsageLimit(.aes_128_gcm_sha256);
    try testing.expectError(error.KeyUpdateRequired, tx.encrypt(.application_data, "x", &wire));

    // RFC 8446 §5.5 — ChaCha20-Poly1305 permits 2^36 records under one key.
    const chacha: Aead = .{ .chacha20_poly1305_sha256 = .init(@splat(0xee)) };
    try testing.expectEqual(
        @as(u64, 1 << 36),
        aead_mod.keyUsageLimit(.chacha20_poly1305_sha256),
    );
    var chacha_tx: RecordLayer.Tx = try .init(&chacha, iv);
    defer chacha_tx.deinit();
    var chacha_rx: RecordLayer.Rx = try .init(&chacha, iv);
    defer chacha_rx.deinit();
    const chacha_record = try chacha_tx.encrypt(.application_data, "chacha", &wire);
    const chacha_dec = try chacha_rx.decrypt(chacha_record);
    try testing.expectEqualSlices(u8, "chacha", chacha_dec.content);
    chacha_tx.seq = 1 << 36;
    try testing.expectError(
        error.KeyUpdateRequired,
        chacha_tx.encrypt(.application_data, "x", &wire),
    );

    // RFC 8446 §5.3 — sequence numbers cannot wrap within one traffic key.
    chacha_tx.seq = math.maxInt(u64);
    try testing.expectError(
        error.SequenceNumberOverflow,
        chacha_tx.encrypt(.application_data, "x", &wire),
    );
    chacha_rx.seq = math.maxInt(u64);
    try testing.expectError(error.SequenceNumberOverflow, chacha_rx.decrypt(&wire));

    // RFC 8446 §7.1 — directional deinit clears its caller-visible bytes.
    var zero_tx: RecordLayer.Tx = try .init(&chacha, iv);
    zero_tx.deinit();
    try testing.expect(mem.allEqual(u8, mem.asBytes(&zero_tx), 0));
    var zero_rx: RecordLayer.Rx = try .init(&chacha, iv);
    zero_rx.deinit();
    try testing.expect(mem.allEqual(u8, mem.asBytes(&zero_rx), 0));
}

test "encryptPrepared/decrypt: round-trip" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rx.deinit();

    const plaintext = "hello, tls";
    var buf: [frame.header_len + plaintext.len + 1 + tag_len]u8 = undefined;
    @memcpy(buf[frame.header_len..][0..plaintext.len], plaintext);

    const record_buf = try tx.encryptPrepared(.application_data, plaintext.len, &buf);
    const result = try rx.decrypt(record_buf);

    try testing.expectEqual(.application_data, result.content_type);
    try testing.expectEqualSlices(u8, plaintext, result.content);
}

test "encrypt/decrypt: round-trip" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rx.deinit();

    const plaintext = "hello, tls";
    var buf: [frame.header_len + plaintext.len + 1 + tag_len]u8 = undefined;

    const record_buf = try tx.encrypt(.application_data, plaintext, &buf);
    const result = try rx.decrypt(record_buf);

    try testing.expectEqual(.application_data, result.content_type);
    try testing.expectEqualSlices(u8, plaintext, result.content);
}

test "encrypt/decrypt: sequence numbers advance" {
    const key: Aes128GcmKey = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rx.deinit();

    var buf: [frame.header_len + 5 + 1 + tag_len]u8 = undefined;

    for (0..3) |_| {
        const encrypted = try tx.encrypt(.application_data, "hello", &buf);
        _ = try rx.decrypt(encrypted);
    }
    try testing.expectEqual(@as(u64, 3), tx.seq);
    try testing.expectEqual(@as(u64, 3), rx.seq);
}

// RFC 8446 §5.2 — AEAD authentication failure zeroes the whole inner plaintext.
test "decrypt: failed auth zeros the whole inner plaintext" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rx.deinit();

    const plaintext = "CENSORED_AFTER_AUTH_FAIL";
    const record_len = frame.header_len + plaintext.len + 1 + tag_len;
    var wire: [record_len]u8 = undefined;
    const record = try tx.encrypt(.application_data, plaintext, &wire);

    const tag_offset = record.len - tag_len;
    const inner_len = record.len - frame.header_len - tag_len;

    // Tamper with one byte of the tag in a copy of the wire record.
    var tampered: [record_len]u8 = undefined;
    @memcpy(&tampered, record);
    tampered[tag_offset] ^= 0xff;

    // Auth failure: seq must not advance.
    try testing.expectError(error.AuthenticationFailed, rx.decrypt(&tampered));
    try testing.expectEqual(@as(u64, 0), rx.seq);

    const inner = tampered[frame.header_len..][0..inner_len];
    for (inner) |byte| try testing.expectEqual(@as(u8, 0), byte);

    // Prove only the tampered record's buffer is affected, not context state:
    // a subsequent valid record (same sequence, fresh buffer) still decrypts.
    var fresh: [record_len]u8 = undefined;
    @memcpy(&fresh, record);
    const result = try rx.decrypt(&fresh);
    try testing.expectEqualSlices(u8, plaintext, result.content);
}

// RFC 8446 §5.2, §5.3 — replaying ciphertext under a later sequence number
// fails AEAD authentication and does not advance the receive sequence again.
test "decrypt: replayed record is rejected" {
    const key: Aes128GcmKey = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rx.deinit();

    var wire: [frame.header_len + 5 + 1 + tag_len]u8 = undefined;
    const record = try tx.encrypt(.application_data, "hello", &wire);
    var replay: [wire.len]u8 = undefined;
    @memcpy(replay[0..record.len], record);

    _ = try rx.decrypt(record);
    try testing.expectEqual(@as(u64, 1), rx.seq);
    try testing.expectError(error.AuthenticationFailed, rx.decrypt(replay[0..record.len]));
    try testing.expectEqual(@as(u64, 1), rx.seq);
}

// RFC 8446 §5.2 — zero-length application data is protected as an inner
// plaintext containing only the real content type byte.
test "encrypt/decrypt: zero-length application data" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rx.deinit();

    var buf: [frame.header_len + 1 + tag_len]u8 = undefined;
    const record = try tx.encrypt(.application_data, "", &buf);
    const dec = try rx.decrypt(record);

    try testing.expectEqual(.application_data, dec.content_type);
    try testing.expectEqual(@as(usize, 0), dec.content.len);
}

// RFC 8446 §5.4 — an all-zero TLSInnerPlaintext has no content type and must
// be rejected after AEAD authentication succeeds.
test "decrypt: rejects all-zero inner plaintext" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer rx.deinit();

    const inner_len = 3;
    var buf: [frame.header_len + inner_len + tag_len]u8 = undefined;
    const header: Header = .init(.application_data, inner_len + tag_len);
    buf[0..frame.header_len].* = mem.toBytes(header);
    @memset(buf[frame.header_len..][0..inner_len], 0);

    var tag: Tag = undefined;
    const npub = construct(&tx.iv, tx.seq);
    try tx.aead.encrypt(
        &tx.ctx,
        buf[frame.header_len..][0..inner_len],
        &tag,
        buf[frame.header_len..][0..inner_len],
        buf[0..frame.header_len],
        &npub,
    );
    buf[frame.header_len + inner_len ..][0..tag_len].* = tag.data;

    try testing.expectError(error.InvalidInnerPlaintext, rx.decrypt(&buf));
}

// RFC 8449 §4 — the negotiated limit counts the complete TLSInnerPlaintext,
// including its content-type byte, in both directions.
test "record_size_limit: inbound and outbound limits include the content type" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    var limited_tx: RecordLayer = try .initLimited(&.{ .aes_128_gcm_sha256 = key }, iv, 64);
    defer limited_tx.deinit();
    var limited_rx: RecordLayer = try .initLimited(&.{ .aes_128_gcm_sha256 = key }, iv, 64);
    defer limited_rx.deinit();
    var peer_tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = key }, iv);
    defer peer_tx.deinit();

    var out: [128]u8 = undefined;
    try testing.expectError(
        error.PlaintextTooLarge,
        limited_tx.encrypt(.application_data, &@as([64]u8, @splat(0x42)), &out),
    );
    const accepted = try limited_tx.encrypt(
        .application_data,
        &@as([63]u8, @splat(0x42)),
        &out,
    );
    const decoded = try limited_rx.decrypt(accepted);
    try testing.expectEqual(@as(usize, 63), decoded.content.len);

    const oversized = try peer_tx.encrypt(
        .application_data,
        &@as([64]u8, @splat(0x42)),
        &out,
    );
    try testing.expectError(error.RecordTooLarge, limited_rx.decrypt(oversized));
}

// RFC 8449 §4 — cloning a live epoch preserves its negotiated record limit.
test "record_size_limit: clone preserves the inner plaintext limit" {
    var layer: RecordLayer = try .initLimited(&.{ .aes_128_gcm_sha256 = .zero }, .zero, 512);
    defer layer.deinit();
    var copy = try layer.clone();
    defer copy.deinit();
    try testing.expectEqual(@as(u16, 512), copy.inner_limit);
}

// RFC 8446 §5.2 — TLSInnerPlaintext length is the application fragment plus
// the inner content type, and the encrypted record carries the AEAD tag.
test "encrypt/decrypt: maximum plaintext fragment length" {
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rx.deinit();

    var plaintext: [frame.max_plaintext_len]u8 = @splat(0xaa);
    var buf: [frame.header_len + frame.max_plaintext_len + 1 + tag_len]u8 = undefined;
    const record = try tx.encrypt(.application_data, &plaintext, &buf);
    const dec = try rx.decrypt(record);

    try testing.expectEqual(@as(usize, buf.len), record.len);
    try testing.expectEqual(.application_data, dec.content_type);
    try testing.expectEqualSlices(u8, &plaintext, dec.content);
}

// RFC 8446 §5.2 — a TLSInnerPlaintext longer than 2^14 + 1 is record_overflow.
test "decrypt: rejects inner plaintext above 2^14 + 1" {
    var tx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer tx.deinit();
    var rx: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rx.deinit();

    const inner_len = frame.max_plaintext_len + 2;
    var buf: [frame.header_len + inner_len + tag_len]u8 = undefined;
    const header: Header = .init(.application_data, inner_len + tag_len);
    buf[0..frame.header_len].* = mem.toBytes(header);
    @memset(buf[frame.header_len..][0 .. inner_len - 1], 0xaa);
    buf[frame.header_len + inner_len - 1] = @backingInt(ContentType.application_data);

    var tag: Tag = undefined;
    const npub = construct(&tx.iv, tx.seq);
    try tx.aead.encrypt(
        &tx.ctx,
        buf[frame.header_len..][0..inner_len],
        &tag,
        buf[frame.header_len..][0..inner_len],
        buf[0..frame.header_len],
        &npub,
    );
    buf[frame.header_len + inner_len ..][0..tag_len].* = tag.data;

    try testing.expectError(error.RecordTooLarge, rx.decrypt(&buf));
    try testing.expectEqual(@as(u64, 0), rx.seq);
}

// RFC 8446 §5.2 — encrypted records carry outer content type application_data.
test "decrypt: wrong content type" {
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rl.deinit();
    var buf = [_]u8{ 22, 0x03, 0x03, 0x00, 0x10 } ++ @as([16]u8, @splat(0));
    try testing.expectError(error.UnexpectedContentType, rl.decrypt(&buf));
}

// RFC 8446 §5.2 — TLSCiphertext must carry an AEAD tag plus inner content type.
test "decrypt: payload shorter than tag" {
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rl.deinit();
    var buf = [_]u8{ 23, 0x03, 0x03, 0x00, 0x04 } ++ @as([4]u8, @splat(0));
    try testing.expectError(error.RecordTooShort, rl.decrypt(&buf));
}

// RFC 8446 §5.2 — the record length field must fit in the received buffer.
test "decrypt: truncated ciphertext record" {
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rl.deinit();
    var buf = [_]u8{ 23, 0x03, 0x03, 0x00, 0x20 } ++ @as([8]u8, @splat(0));
    try testing.expectError(error.BufferTooShort, rl.decrypt(&buf));
}

// RFC 8446 §5.3 — sequence numbers cannot wrap within one traffic key.
test "decrypt: sequence number overflow" {
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rl.deinit();
    rl.seq = math.maxInt(u64);
    var buf = [_]u8{ 23, 0x03, 0x03, 0x00, 0x14 } ++ @as([20]u8, @splat(0));
    try testing.expectError(error.SequenceNumberOverflow, rl.decrypt(&buf));
}

// RFC 8446 §5.2 — record decryption must reject arbitrary TLSCiphertext bytes
// without panics, out-of-bounds access, or sequence desynchronization.
fn fuzzDecrypt(_: void, input: []const u8) anyerror!void {
    var rl: RecordLayer = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rl.deinit();
    var rx: RecordLayer.Rx = try .init(&.{ .aes_128_gcm_sha256 = .zero }, .zero);
    defer rx.deinit();

    var buf: [frame.max_wire_record_len + 64]u8 = undefined;
    const n = @min(input.len, buf.len);
    @memcpy(buf[0..n], input[0..n]);
    if (rl.decrypt(buf[0..n])) |_| {} else |_| {}
    @memcpy(buf[0..n], input[0..n]);
    if (rx.decrypt(buf[0..n])) |_| {} else |_| {}
}

// RFC 8446 §5.2 — malformed encrypted records are covered by fuzzing.
test "fuzz: decrypt handles arbitrary input" {
    const tag_only = [_]u8{ 23, 0x03, 0x03, 0x00, 0x10 } ++ @as([16]u8, @splat(0));
    const corpus: []const []const u8 = &.{
        &.{},
        &.{ 23, 0x03, 0x03, 0x00, 0x04 },
        &tag_only,
    };
    try fuzz_compat.fuzzBytes(fuzzDecrypt, {}, .{ .corpus = corpus });
}
